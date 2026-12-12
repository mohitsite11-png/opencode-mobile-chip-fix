package ai.opencode.feature.settings

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.PasteboardClient
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.haptics.Haptic
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.log.AppLog
import ai.opencode.core.store.Effect
import ai.opencode.core.store.Reduced
import ai.opencode.core.store.Reducer
import ai.opencode.core.store.cancellable
import ai.opencode.core.strings.localized
import ai.opencode.feature.settings.serverdetails.OpenURLClient
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeFormAnswer
import ai.opencode.server.model.OpenCodeFormFieldType
import ai.opencode.server.model.OpenCodeFormValue
import ai.opencode.server.model.OpenCodeIntegration
import ai.opencode.server.model.OpenCodeIntegration.Method
import ai.opencode.server.model.OpenCodeModel
import ai.opencode.server.model.OpenCodeOAuthAttempt
import ai.opencode.server.model.OpenCodeOAuthStatus
import ai.opencode.server.retry.NetworkRetry
import ai.opencode.server.retry.RetryPolicy
import kotlinx.coroutines.CancellationException
import java.net.URI
import java.net.URLDecoder
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

/**
 * Settings › Connections, where the composer's `/connect` lands: the server's providers and their
 * accounts, and a sheet that connects one step by step, as the desktop app's `/connect` does. A
 * method's questions come first, then its own step: an API key, a browser sign-in, or a login on
 * the server's machine. SettingsFeature drops this state when the pages leave, which cancels its
 * effects.
 */
class ConnectionsFeature : Reducer<ConnectionsFeature.State, ConnectionsFeature.Action> {
    /** The sheet open over the pages, for one provider. */
    data class Sheet(
        val integrationID: String,
        val step: Step,
        /** Opened by Add Account from the provider's accounts, so Back returns there. */
        val returnsToAccounts: Boolean = false,
    )

    /** What the accounts step is changing about one account. */
    sealed interface Editing {
        data class Renaming(val credentialID: String) : Editing
        data class Removing(val credentialID: String) : Editing
    }

    sealed interface Step {
        /** A connected provider's accounts: switch, rename, remove, add. */
        data class Accounts(val editing: Editing? = null, val busyCredentialID: String? = null, val error: String? = null) : Step

        /** The ways to connect. A provider with none is set up by environment variables only. */
        data object Methods : Step

        data class Form(val method: Method, val form: ConnectForm, val error: String? = null) : Step

        data class Key(val method: Method.Key, val answer: OpenCodeFormAnswer, val isSubmitting: Boolean = false, val error: String? = null) : Step

        /** A login on the server's machine, shown before the server uses or runs it. */
        data class Confirm(val method: Method, val answer: OpenCodeFormAnswer) : Step

        data class Starting(val method: Method, val answer: OpenCodeFormAnswer) : Step

        /** Waiting for the browser sign-in; with [OpenCodeOAuthAttempt.paste] it also takes the pasted redirect address. */
        data class Browser(
            val method: Method.OAuth,
            val answer: OpenCodeFormAnswer,
            val attempt: OpenCodeOAuthAttempt,
            val isSubmittingPaste: Boolean = false,
            val pasteAccepted: Boolean = false,
            val error: String? = null,
        ) : Step

        data class Code(
            val method: Method.OAuth,
            val answer: OpenCodeFormAnswer,
            val attempt: OpenCodeOAuthAttempt,
            val isSubmitting: Boolean = false,
            val error: String? = null,
        ) : Step

        data class Command(val method: Method.Command, val attemptID: String, val output: String = "") : Step

        data class Failed(val method: Method, val answer: OpenCodeFormAnswer, val message: String) : Step

        /** Connected; [models] is the provider's models once read. */
        data class Connected(val models: List<OpenCodeModel>? = null) : Step
    }

    data class State(
        val server: OpenCodeServer,
        /** Opened by `/connect`: a model picked after connecting goes to that session. */
        val picksModel: Boolean = false,
        val integrations: List<OpenCodeIntegration>? = null,
        val isLoading: Boolean = false,
        val error: String? = null,
        val sheet: Sheet? = null,
    ) {
        val connectedIntegrations: List<OpenCodeIntegration>
            get() = integrations.orEmpty().filter { it.isConnected }

        val popularIntegrations: List<OpenCodeIntegration>
            get() = popularProviderIDs.mapNotNull { integration(it) }.filter { !it.isConnected }

        val otherIntegrations: List<OpenCodeIntegration>
            get() = integrations.orEmpty().filter { it.id !in popularProviderIDs && !it.isConnected }

        fun integration(id: String): OpenCodeIntegration? = integrations?.firstOrNull { it.id == id }

        /** Providers whose name or ID contains [query], those that start with it first. */
        fun searchResults(query: String): List<OpenCodeIntegration> {
            val trimmed = query.trim()
            if (trimmed.isEmpty()) return emptyList()
            val prefixMatches = mutableListOf<OpenCodeIntegration>()
            val otherMatches = mutableListOf<OpenCodeIntegration>()
            for (integration in integrations.orEmpty()) {
                if (integration.name.startsWith(trimmed, ignoreCase = true) || integration.id.startsWith(trimmed, ignoreCase = true)) {
                    prefixMatches += integration
                } else if (integration.name.contains(trimmed, ignoreCase = true) || integration.id.contains(trimmed, ignoreCase = true)) {
                    otherMatches += integration
                }
            }
            return prefixMatches + otherMatches
        }

        /** Whether the sheet's Back has somewhere to go; the close button is always there. */
        val canGoBack: Boolean
            get() {
                val sheet = sheet ?: return false
                val leavesMethod = sheet.returnsToAccounts || (integration(sheet.integrationID)?.methods?.size ?: 0) > 1
                return when (val step = sheet.step) {
                    is Step.Accounts -> step.editing != null
                    Step.Methods -> sheet.returnsToAccounts
                    is Step.Connected -> false
                    is Step.Form -> step.form.asked.isNotEmpty() || leavesMethod
                    else -> leavesMethod || lastQuestion(step) != null
                }
            }

        internal fun withStep(step: Step): State = copy(sheet = sheet?.copy(step = step))
    }

    sealed interface Action {
        data object Task : Action
        data object RefreshPulled : Action
        data class Loaded(val integrations: List<OpenCodeIntegration>) : Action
        data class LoadFailed(val message: String) : Action

        /** A provider's row: its accounts when it has any, else the ways to connect it. */
        data class ProviderTapped(val id: String) : Action
        data object SheetDismissed : Action
        data object BackTapped : Action

        data object AddAccountTapped : Action
        data class AccountTapped(val credentialID: String) : Action
        data class RenameTapped(val credentialID: String) : Action
        data class RemoveTapped(val credentialID: String) : Action
        data class RenameSubmitted(val label: String) : Action
        data object RemoveConfirmed : Action
        /** An account change ended; [error] is why it failed. */
        data class AccountChanged(val error: String?) : Action

        data class MethodPicked(val method: Method) : Action
        /** The answer to the form's current question; null skips it. */
        data class FormAnswered(val value: OpenCodeFormValue?) : Action
        data object FormLinkTapped : Action
        data class KeySubmitted(val key: String) : Action
        data object ConfirmTapped : Action
        data object RetryTapped : Action
        data class SignInStarted(val integrationID: String, val method: Method.OAuth, val attempt: OpenCodeOAuthAttempt) : Action
        data class CommandStarted(val integrationID: String, val method: Method.Command, val attemptID: String) : Action
        data class CommandPrinted(val attemptID: String, val output: String) : Action
        data object OpenBrowserTapped : Action
        /** The authorization code, or the pasted redirect address of a browser sign-in. */
        data class CodeSubmitted(val code: String) : Action
        data class PasteAccepted(val attemptID: String) : Action
        data class CodeRejected(val attemptID: String, val message: String) : Action
        data class CopyTapped(val text: String) : Action
        data class ConnectFinished(val integrationID: String, val status: OpenCodeOAuthStatus) : Action

        data class ModelsLoaded(val integrationID: String, val models: List<OpenCodeModel>) : Action
        /** A model picked after connecting; SettingsFeature hands it to the session. */
        data class ModelPicked(val model: OpenCodeModel) : Action
    }

    private enum class CancelID { Load, Connect, Submit, Key, Models, Account }

    companion object {
        /** Well-known providers, listed first in Add Provider when the server has them, in the desktop app's order. */
        val popularProviderIDs = listOf(
            "opencode-go", "opencode", "google-ai-plan", "openai", "anthropic", "claude-agent", "github-copilot", "google", "openrouter", "vercel",
        )

        private val signInPollInterval: Duration = 2.seconds
        private const val signInPollLimit = 150

        /** The method's last question, with its answers, for Back out of a step that came after them. */
        internal fun lastQuestion(step: Step): Step.Form? {
            val (method, answer) = when (step) {
                is Step.Key -> step.method to step.answer
                is Step.Confirm -> step.method to step.answer
                is Step.Starting -> step.method to step.answer
                is Step.Browser -> step.method to step.answer
                is Step.Code -> step.method to step.answer
                is Step.Failed -> step.method to step.answer
                else -> return null
            }
            val form = ConnectForm.answered(method.form, answer).goingBack() ?: return null
            return Step.Form(method, form)
        }
    }

    override fun reduce(state: State, action: Action): Reduced<State, Action> = when (action) {
        Action.Task -> load(state)

        Action.RefreshPulled -> load(state)

        is Action.Loaded -> loaded(state, action.integrations)

        is Action.LoadFailed -> Reduced(state.copy(isLoading = false, error = action.message))

        is Action.ProviderTapped -> providerTapped(state, action.id)

        Action.SheetDismissed -> Reduced(state.copy(sheet = null), stop(state))

        Action.BackTapped -> backTapped(state)

        Action.AddAccountTapped -> {
            val integration = state.sheet?.let { state.integration(it.integrationID) }
            if (integration == null || state.sheet.step !is Step.Accounts) Reduced(state) else startConnect(state, integration, returnsToAccounts = true)
        }

        is Action.AccountTapped -> accountTapped(state, action.credentialID)

        is Action.RenameTapped -> editing(state, Editing.Renaming(action.credentialID))

        is Action.RemoveTapped -> editing(state, Editing.Removing(action.credentialID))

        is Action.RenameSubmitted -> renameSubmitted(state, action.label.trim())

        Action.RemoveConfirmed -> removeConfirmed(state)

        is Action.AccountChanged -> accountChanged(state, action.error)

        is Action.MethodPicked -> if (state.sheet?.step != Step.Methods) Reduced(state) else select(state, action.method, answer = null)

        is Action.FormAnswered -> formAnswered(state, action.value)

        Action.FormLinkTapped -> {
            val link = (state.sheet?.step as? Step.Form)?.form?.current?.url
            val url = link?.let { runCatching { URI(it) }.getOrNull() }
            if (url == null) Reduced(state) else Reduced(state, Effect.merge(play(Haptic.tap), open(url)))
        }

        is Action.KeySubmitted -> keySubmitted(state, action.key.trim())

        Action.ConfirmTapped -> {
            val step = state.sheet?.step as? Step.Confirm
            if (step == null) Reduced(state) else start(state, step.method, step.answer)
        }

        Action.RetryTapped -> {
            val step = state.sheet?.step as? Step.Failed
            if (step == null) Reduced(state) else start(state, step.method, step.answer)
        }

        is Action.SignInStarted -> signInStarted(state, action)

        is Action.CommandStarted -> commandStarted(state, action)

        is Action.CommandPrinted -> {
            val step = state.sheet?.step as? Step.Command
            if (step == null || step.attemptID != action.attemptID) Reduced(state) else Reduced(state.withStep(step.copy(output = action.output)))
        }

        Action.OpenBrowserTapped -> {
            val url = when (val step = state.sheet?.step) {
                is Step.Browser -> step.attempt.url
                is Step.Code -> step.attempt.url
                else -> null
            }
            if (url == null) Reduced(state) else Reduced(state, Effect.merge(play(Haptic.tap), open(url)))
        }

        is Action.CodeSubmitted -> codeSubmitted(state, action.code.trim())

        is Action.PasteAccepted -> {
            val step = state.sheet?.step as? Step.Browser
            if (step == null || step.attempt.attemptID != action.attemptID) {
                Reduced(state)
            } else {
                Reduced(state.withStep(step.copy(isSubmittingPaste = false, pasteAccepted = true)))
            }
        }

        is Action.CodeRejected -> codeRejected(state, action.attemptID, action.message)

        is Action.CopyTapped -> Reduced(
            state,
            Effect.merge(play(Haptic.tap), Effect.run { _ -> dependency(PasteboardClient).setString(action.text) }),
        )

        is Action.ConnectFinished -> connectFinished(state, action.integrationID, action.status)

        is Action.ModelsLoaded -> {
            val sheet = state.sheet
            if (sheet == null || sheet.integrationID != action.integrationID || sheet.step !is Step.Connected) {
                Reduced(state)
            } else {
                Reduced(state.withStep(Step.Connected(action.models)))
            }
        }

        is Action.ModelPicked -> Reduced(state.copy(sheet = null))
    }

    private fun play(haptic: Haptic): Effect<Action> = Effect.run { _ -> dependency(HapticsClient).play(haptic) }

    private fun open(url: URI): Effect<Action> = Effect.run { _ -> dependency(OpenURLClient).open(url) }

    // Opening, closing and Back

    private fun providerTapped(state: State, id: String): Reduced<State, Action> {
        val integration = state.integration(id) ?: return Reduced(state)
        val stopped = stop(state)
        if (integration.isConnected) return Reduced(state.copy(sheet = Sheet(id, Step.Accounts())), stopped)
        val started = startConnect(state, integration, returnsToAccounts = false)
        return Reduced(started.state, Effect.merge(stopped, started.effect))
    }

    /** Shows the ways to connect, or goes straight into the only one. */
    private fun startConnect(state: State, integration: OpenCodeIntegration, returnsToAccounts: Boolean): Reduced<State, Action> {
        val next = state.copy(sheet = Sheet(integration.id, Step.Methods, returnsToAccounts))
        val only = integration.methods.singleOrNull() ?: return Reduced(next)
        return select(next, only, answer = null)
    }

    /** Stops what the open step left running: its effects, and the sign-in or command still open on the server. */
    private fun stop(state: State): Effect<Action> {
        val sheet = state.sheet ?: return Effect.none()
        val server = state.server
        val integrationID = sheet.integrationID
        val effects: Effect<Action> = Effect.merge(Effect.cancel(CancelID.Connect), Effect.cancel(CancelID.Submit), Effect.cancel(CancelID.Models))
        return when (val step = sheet.step) {
            is Step.Browser -> Effect.merge(effects, cancelSignIn(server, integrationID, step.attempt.attemptID))
            is Step.Code -> Effect.merge(effects, cancelSignIn(server, integrationID, step.attempt.attemptID))
            is Step.Command -> Effect.merge(effects, cancelCommand(server, integrationID, step.attemptID))
            else -> effects
        }
    }

    private fun cancelSignIn(server: OpenCodeServer, integrationID: String, attemptID: String): Effect<Action> = Effect.run {
        try {
            dependency(OpenCodeClient).cancelIntegrationOAuth(server, integrationID, attemptID)
        } catch (_: OpenCodeClientError) {
        }
    }

    private fun cancelCommand(server: OpenCodeServer, integrationID: String, attemptID: String): Effect<Action> = Effect.run {
        try {
            dependency(OpenCodeClient).cancelIntegrationCommand(server, integrationID, attemptID)
        } catch (_: OpenCodeClientError) {
        }
    }

    private fun backTapped(state: State): Reduced<State, Action> {
        val sheet = state.sheet ?: return Reduced(state)
        return when (val step = sheet.step) {
            is Step.Accounts -> Reduced(state.withStep(step.copy(editing = null, error = null)))
            Step.Methods -> if (sheet.returnsToAccounts) Reduced(state.copy(sheet = Sheet(sheet.integrationID, Step.Accounts()))) else Reduced(state)
            is Step.Connected -> Reduced(state)
            is Step.Form -> {
                val previous = step.form.goingBack()
                if (previous == null) Reduced(leavingMethod(state, sheet)) else Reduced(state.withStep(Step.Form(step.method, previous)))
            }
            is Step.Browser, is Step.Code, is Step.Command -> Reduced(steppingBack(state, sheet), Effect.merge(play(Haptic.cancel), stop(state)))
            else -> Reduced(steppingBack(state, sheet), stop(state))
        }
    }

    /** Back to the method's last question when it asked any, else out of the method. */
    private fun steppingBack(state: State, sheet: Sheet): State {
        val question = lastQuestion(sheet.step) ?: return leavingMethod(state, sheet)
        return state.withStep(question)
    }

    /** Back out of a method: to the ways to connect when there are several, else to where the sheet came from. */
    private fun leavingMethod(state: State, sheet: Sheet): State {
        val methods = state.integration(sheet.integrationID)?.methods.orEmpty()
        return when {
            methods.size > 1 -> state.withStep(Step.Methods)
            sheet.returnsToAccounts -> state.copy(sheet = Sheet(sheet.integrationID, Step.Accounts()))
            else -> state.copy(sheet = null)
        }
    }

    // Accounts

    private fun accountsStep(state: State): Step.Accounts? = state.sheet?.step as? Step.Accounts

    private fun editing(state: State, editing: Editing): Reduced<State, Action> {
        val step = accountsStep(state) ?: return Reduced(state)
        if (step.busyCredentialID != null) return Reduced(state)
        return Reduced(state.withStep(step.copy(editing = editing, error = null)))
    }

    private fun accountTapped(state: State, credentialID: String): Reduced<State, Action> {
        val step = accountsStep(state) ?: return Reduced(state)
        val active = state.sheet?.let { state.integration(it.integrationID) }?.activeCredentialID
        if (step.busyCredentialID != null || credentialID == active) return Reduced(state)
        return changeAccount(state, step, credentialID) { client, server -> client.activateCredential(server, credentialID) }
    }

    private fun renameSubmitted(state: State, label: String): Reduced<State, Action> {
        val step = accountsStep(state) ?: return Reduced(state)
        val renaming = step.editing as? Editing.Renaming ?: return Reduced(state)
        if (step.busyCredentialID != null || label.isEmpty()) return Reduced(state)
        return changeAccount(state, step, renaming.credentialID) { client, server -> client.renameCredential(server, renaming.credentialID, label) }
    }

    private fun removeConfirmed(state: State): Reduced<State, Action> {
        val step = accountsStep(state) ?: return Reduced(state)
        val removing = step.editing as? Editing.Removing ?: return Reduced(state)
        if (step.busyCredentialID != null) return Reduced(state)
        return changeAccount(state, step, removing.credentialID) { client, server -> client.removeCredential(server, removing.credentialID) }
    }

    private fun changeAccount(
        state: State,
        step: Step.Accounts,
        credentialID: String,
        change: suspend (OpenCodeClient, OpenCodeServer) -> Unit,
    ): Reduced<State, Action> {
        val server = state.server
        return Reduced(
            state.withStep(step.copy(busyCredentialID = credentialID, error = null)),
            Effect.merge(
                play(Haptic.tap),
                Effect.run<Action> { send ->
                    try {
                        change(dependency(OpenCodeClient), server)
                        send(Action.AccountChanged(null))
                    } catch (error: OpenCodeClientError) {
                        send(Action.AccountChanged(error.message))
                    }
                }.cancellable(CancelID.Account, cancelInFlight = true),
            ),
        )
    }

    private fun accountChanged(state: State, error: String?): Reduced<State, Action> {
        val step = accountsStep(state)
        if (error != null) {
            if (step == null) return Reduced(state)
            return Reduced(state.withStep(step.copy(busyCredentialID = null, error = error)), play(Haptic.error))
        }
        val next = if (step == null) state else state.withStep(Step.Accounts())
        val loading = load(next)
        return Reduced(loading.state, Effect.merge(play(Haptic.success), loading.effect))
    }

    // Connecting

    /** Asks the method's questions first, then moves to the method's own step. */
    private fun select(state: State, method: Method, answer: OpenCodeFormAnswer?): Reduced<State, Action> {
        var resolved = answer
        if (resolved == null) {
            val form = ConnectForm.start(method.form)
            if (!form.isComplete) return Reduced(state.withStep(Step.Form(method, form)))
            resolved = form.answer
        }
        return when (method) {
            is Method.Key -> Reduced(state.withStep(Step.Key(method, resolved)))
            is Method.External, is Method.Command -> Reduced(state.withStep(Step.Confirm(method, resolved)))
            is Method.OAuth -> start(state, method, resolved)
        }
    }

    private fun formAnswered(state: State, value: OpenCodeFormValue?): Reduced<State, Action> {
        val step = state.sheet?.step as? Step.Form ?: return Reduced(state)
        val field = step.form.current ?: return Reduced(state)
        var answer = value
        var problem: String? = null
        if (value is OpenCodeFormValue.Str) {
            val text = value.value.trim()
            val isNumber = field.type == OpenCodeFormFieldType.Number || field.type == OpenCodeFormFieldType.Integer
            answer = when {
                text.isEmpty() -> null
                isNumber -> OpenCodeFormValue.typedNumber(text)
                else -> OpenCodeFormValue.Str(text)
            }
            if (text.isNotEmpty() && answer == null) problem = localized(R.string.settings_connections_form_number)
        }
        if (value is OpenCodeFormValue.Strings && value.values.isEmpty()) answer = null
        if (problem == null) problem = field.validationError(answer)
        if (problem != null) return Reduced(state.withStep(step.copy(error = problem)), play(Haptic.error))

        val form = step.form.answering(answer)
        if (!form.isComplete) return Reduced(state.withStep(Step.Form(step.method, form)))
        return select(state, step.method, form.answer)
    }

    private fun keySubmitted(state: State, key: String): Reduced<State, Action> {
        val sheet = state.sheet ?: return Reduced(state)
        val step = sheet.step as? Step.Key ?: return Reduced(state)
        if (key.isEmpty() || step.isSubmitting) return Reduced(state)
        val server = state.server
        val integrationID = sheet.integrationID
        return Reduced(
            state.withStep(step.copy(isSubmitting = true, error = null)),
            Effect.merge(
                play(Haptic.tap),
                Effect.run<Action> { send ->
                    try {
                        dependency(OpenCodeClient).connectIntegrationKey(server, integrationID, key, step.answer)
                        send(Action.ConnectFinished(integrationID, OpenCodeOAuthStatus.Complete))
                    } catch (error: OpenCodeClientError) {
                        send(Action.ConnectFinished(integrationID, OpenCodeOAuthStatus.Failed(error.message)))
                    }
                }.cancellable(CancelID.Key, cancelInFlight = true),
            ),
        )
    }

    /** Starts a browser sign-in, a login command, or a connect with the login on the server's machine. */
    private fun start(state: State, method: Method, answer: OpenCodeFormAnswer): Reduced<State, Action> {
        val sheet = state.sheet ?: return Reduced(state)
        val server = state.server
        val integrationID = sheet.integrationID
        val known = state.integration(integrationID)?.accounts.orEmpty().mapNotNull { it.credentialID }.toSet()
        return Reduced(
            state.withStep(Step.Starting(method, answer)),
            Effect.merge(
                play(Haptic.tap),
                Effect.run<Action> { send ->
                    try {
                        val client = dependency(OpenCodeClient)
                        when (method) {
                            is Method.OAuth -> {
                                val attempt = client.startIntegrationOAuthMethod(server, integrationID, method.id, answer)
                                send(Action.SignInStarted(integrationID, method, attempt))
                            }
                            is Method.Command -> {
                                val attemptID = client.startIntegrationCommand(server, integrationID, method.id)
                                send(Action.CommandStarted(integrationID, method, attemptID))
                            }
                            is Method.External -> {
                                client.connectIntegrationExternal(server, integrationID, method.id, answer)
                                // The server saves a login it can't use too, with the reason on the new account.
                                val added = client.integrations(server).firstOrNull { it.id == integrationID }?.accounts.orEmpty()
                                    .filter { it.credentialID != null && it.credentialID !in known }
                                val problem = added.firstNotNullOfOrNull { it.problem }
                                if (problem == null) {
                                    send(Action.ConnectFinished(integrationID, OpenCodeOAuthStatus.Complete))
                                } else {
                                    for (account in added) client.removeCredential(server, account.credentialID ?: continue)
                                    send(Action.ConnectFinished(integrationID, OpenCodeOAuthStatus.Failed(problem)))
                                }
                            }
                            is Method.Key -> Unit
                        }
                    } catch (error: OpenCodeClientError) {
                        send(Action.ConnectFinished(integrationID, OpenCodeOAuthStatus.Failed(error.message)))
                    }
                }.cancellable(CancelID.Connect, cancelInFlight = true),
            ),
        )
    }

    private fun signInStarted(state: State, action: Action.SignInStarted): Reduced<State, Action> {
        val server = state.server
        val sheet = state.sheet
        val starting = sheet?.step as? Step.Starting
        if (sheet == null || starting == null || sheet.integrationID != action.integrationID || starting.method != action.method) {
            return Reduced(state, cancelSignIn(server, action.integrationID, action.attempt.attemptID))
        }
        val attempt = action.attempt
        if (attempt.mode != OpenCodeOAuthAttempt.Mode.Auto) {
            return Reduced(state.withStep(Step.Code(action.method, starting.answer, attempt)), open(attempt.url))
        }
        return Reduced(
            state.withStep(Step.Browser(action.method, starting.answer, attempt)),
            Effect.merge(
                open(attempt.url),
                Effect.run<Action> { send ->
                    val status = NetworkRetry.policy.withValue(RetryPolicy.once) { poll(server, action.integrationID, attempt.attemptID) }
                    send(Action.ConnectFinished(action.integrationID, status))
                }.cancellable(CancelID.Connect, cancelInFlight = true),
            ),
        )
    }

    private fun commandStarted(state: State, action: Action.CommandStarted): Reduced<State, Action> {
        val server = state.server
        val sheet = state.sheet
        val starting = sheet?.step as? Step.Starting
        if (sheet == null || starting == null || sheet.integrationID != action.integrationID || starting.method != action.method) {
            return Reduced(state, cancelCommand(server, action.integrationID, action.attemptID))
        }
        return Reduced(
            state.withStep(Step.Command(action.method, action.attemptID)),
            Effect.run<Action> { send ->
                val client = dependency(OpenCodeClient)
                val clock = dependency(Clock)
                var printed = ""
                var status: OpenCodeOAuthStatus = OpenCodeOAuthStatus.Expired
                NetworkRetry.policy.withValue(RetryPolicy.once) {
                    for (attempt in 0 until signInPollLimit) {
                        try {
                            if (attempt > 0) clock.sleep(signInPollInterval)
                            val progress = client.integrationCommandStatus(server, action.integrationID, action.attemptID)
                            if (progress.status != OpenCodeOAuthStatus.Pending) {
                                status = progress.status
                                break
                            }
                            if (progress.output != printed) {
                                printed = progress.output
                                send(Action.CommandPrinted(action.attemptID, printed))
                            }
                        } catch (cancellation: CancellationException) {
                            throw cancellation
                        } catch (_: Exception) {
                        }
                    }
                }
                send(Action.ConnectFinished(action.integrationID, status))
            }.cancellable(CancelID.Connect, cancelInFlight = true),
        )
    }

    private fun codeSubmitted(state: State, code: String): Reduced<State, Action> {
        val sheet = state.sheet ?: return Reduced(state)
        if (code.isEmpty()) return Reduced(state)
        val server = state.server
        val integrationID = sheet.integrationID
        return when (val step = sheet.step) {
            is Step.Code -> {
                if (step.isSubmitting) return Reduced(state)
                val attemptID = step.attempt.attemptID
                Reduced(
                    state.withStep(step.copy(isSubmitting = true, error = null)),
                    Effect.merge(
                        play(Haptic.tap),
                        Effect.run<Action> { send ->
                            try {
                                dependency(OpenCodeClient).completeIntegrationOAuth(server, integrationID, attemptID, code)
                                // The server takes a code even for a sign-in that already failed; its status says how it went.
                                val status = NetworkRetry.policy.withValue(RetryPolicy.once) { poll(server, integrationID, attemptID, checksFirst = true) }
                                send(Action.ConnectFinished(integrationID, status))
                            } catch (error: OpenCodeClientError) {
                                send(Action.CodeRejected(attemptID, error.message))
                            }
                        }.cancellable(CancelID.Connect, cancelInFlight = true),
                    ),
                )
            }
            is Step.Browser -> {
                if (!step.attempt.paste || step.isSubmittingPaste || step.pasteAccepted) return Reduced(state)
                val attemptID = step.attempt.attemptID
                // The paste only hands the server the address: the poll keeps running and reports how the sign-in ends.
                Reduced(
                    state.withStep(step.copy(isSubmittingPaste = true, error = null)),
                    Effect.merge(
                        play(Haptic.tap),
                        Effect.run<Action> { send ->
                            try {
                                dependency(OpenCodeClient).completeIntegrationOAuth(server, integrationID, attemptID, code)
                                send(Action.PasteAccepted(attemptID))
                            } catch (error: OpenCodeClientError) {
                                send(Action.CodeRejected(attemptID, error.message))
                            }
                        }.cancellable(CancelID.Submit, cancelInFlight = true),
                    ),
                )
            }
            else -> Reduced(state)
        }
    }

    private fun codeRejected(state: State, attemptID: String, message: String): Reduced<State, Action> {
        val sheet = state.sheet ?: return Reduced(state)
        val name = state.integration(sheet.integrationID)?.name ?: sheet.integrationID
        val shown = message.trim().ifEmpty { localized(R.string.settings_connections_code_failed, name) }
        return when (val step = sheet.step) {
            is Step.Code ->
                if (step.attempt.attemptID != attemptID) Reduced(state)
                else Reduced(state.withStep(step.copy(isSubmitting = false, error = shown)), play(Haptic.error))
            is Step.Browser ->
                if (step.attempt.attemptID != attemptID) Reduced(state)
                else Reduced(state.withStep(step.copy(isSubmittingPaste = false, error = shown)), play(Haptic.error))
            else -> Reduced(state)
        }
    }

    private fun connectFinished(state: State, integrationID: String, status: OpenCodeOAuthStatus): Reduced<State, Action> {
        val sheet = state.sheet
        val isShown = sheet != null && sheet.integrationID == integrationID
        if (status == OpenCodeOAuthStatus.Complete) {
            val next = if (isShown) state.withStep(Step.Connected()) else state
            val loading = load(next)
            val models = if (isShown) loadModels(state.server, integrationID) else Effect.none()
            return Reduced(loading.state, Effect.merge(play(Haptic.success), loading.effect, models))
        }
        if (sheet == null || !isShown) return Reduced(state)

        val name = state.integration(integrationID)?.name ?: integrationID
        val detail = (status as? OpenCodeOAuthStatus.Failed)?.message.orEmpty()
        val message = when {
            status == OpenCodeOAuthStatus.Expired -> localized(R.string.settings_connections_sign_in_expired, name)
            detail.isNotEmpty() -> detail
            else -> localized(R.string.settings_connections_connect_failed, name)
        }
        AppLog.network.notice("provider connect ended without completing")
        val failed = when (val step = sheet.step) {
            is Step.Key -> step.copy(isSubmitting = false, error = message)
            is Step.Starting -> Step.Failed(step.method, step.answer, message)
            is Step.Browser -> Step.Failed(step.method, step.answer, message)
            is Step.Code -> Step.Failed(step.method, step.answer, message)
            is Step.Command -> Step.Failed(step.method, emptyMap(), message)
            else -> return Reduced(state)
        }
        val cleanup = if (status == OpenCodeOAuthStatus.Expired) stop(state) else Effect.none()
        return Reduced(state.withStep(failed), Effect.merge(cleanup, play(Haptic.error)))
    }

    /** Checks the sign-in every [signInPollInterval] until it settles; [checksFirst] checks once before the first wait. */
    private suspend fun poll(server: OpenCodeServer, integrationID: String, attemptID: String, checksFirst: Boolean = false): OpenCodeOAuthStatus {
        val client = dependency(OpenCodeClient)
        val clock = dependency(Clock)
        repeat(signInPollLimit) { attempt ->
            try {
                if (attempt > 0 || !checksFirst) clock.sleep(signInPollInterval)
                val status = client.integrationOAuthStatus(server, integrationID, attemptID)
                if (status != OpenCodeOAuthStatus.Pending) return status
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (_: Exception) {
            }
        }
        return OpenCodeOAuthStatus.Expired
    }

    // Reading

    private fun loaded(state: State, integrations: List<OpenCodeIntegration>): Reduced<State, Action> {
        var next = state.copy(isLoading = false, error = null, integrations = integrations)
        val sheet = next.sheet
        // The last account went: there is nothing left to manage.
        if (sheet != null && sheet.step is Step.Accounts && next.integration(sheet.integrationID)?.isConnected != true) next = next.copy(sheet = null)
        return Reduced(next)
    }

    private fun load(state: State): Reduced<State, Action> {
        val server = state.server
        return Reduced(
            state.copy(isLoading = true),
            Effect.run<Action> { send ->
                try {
                    send(Action.Loaded(dependency(OpenCodeClient).integrations(server)))
                } catch (error: OpenCodeClientError) {
                    send(Action.LoadFailed(error.message))
                }
            }.cancellable(CancelID.Load, cancelInFlight = true),
        )
    }

    /** The provider's models, for the list shown after connecting. An empty list when they can't be read. */
    private fun loadModels(server: OpenCodeServer, integrationID: String): Effect<Action> = Effect.run<Action> { send ->
        val models = try {
            dependency(OpenCodeClient).modelCatalog(server, null).models.filter { it.providerID == integrationID }
        } catch (_: OpenCodeClientError) {
            emptyList()
        }
        send(Action.ModelsLoaded(integrationID, models))
    }.cancellable(CancelID.Models, cancelInFlight = true)
}

/**
 * The code a device sign-in asks to be confirmed in the browser: the sign-in address's
 * `user_code`, else what follows the last colon of the instructions.
 */
internal val OpenCodeOAuthAttempt.deviceCode: String?
    get() {
        for (pair in url.rawQuery.orEmpty().split("&")) {
            val parts = pair.split("=", limit = 2)
            if (parts.size == 2 && parts[0] == "user_code") return URLDecoder.decode(parts[1], "UTF-8")
        }
        if (!instructions.contains(":")) return null
        return instructions.substringAfterLast(":").trim().ifEmpty { null }
    }