package ai.opencode.feature.settings

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.TestClock
import ai.opencode.core.haptics.HapticsClient
import ai.opencode.core.store.TestStore
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.settings.ConnectionsFeature.Action
import ai.opencode.feature.settings.ConnectionsFeature.Editing
import ai.opencode.feature.settings.ConnectionsFeature.Sheet
import ai.opencode.feature.settings.ConnectionsFeature.State
import ai.opencode.feature.settings.ConnectionsFeature.Step
import ai.opencode.feature.settings.serverdetails.OpenURLClient
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeAccount
import ai.opencode.server.model.OpenCodeCommandStatus
import ai.opencode.server.model.OpenCodeFormAnswer
import ai.opencode.server.model.OpenCodeFormCondition
import ai.opencode.server.model.OpenCodeFormField
import ai.opencode.server.model.OpenCodeFormFieldType
import ai.opencode.server.model.OpenCodeFormOption
import ai.opencode.server.model.OpenCodeFormValue
import ai.opencode.server.model.OpenCodeIntegration
import ai.opencode.server.model.OpenCodeIntegration.Method
import ai.opencode.server.model.OpenCodeModel
import ai.opencode.server.model.OpenCodeModelCatalog
import ai.opencode.server.model.OpenCodeOAuthAttempt
import ai.opencode.server.model.OpenCodeOAuthStatus
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.net.URI
import kotlin.time.Duration.Companion.seconds

/** Settings › Connections, where the composer's `/connect` lands. */
class ConnectionsTests {
    @get:Rule val isolation = TestIsolationRule()

    private val server = OpenCodeServer(url = "http://127.0.0.1:4096", username = "opencode", password = "secret")

    private val chatGPT = Method.OAuth(id = "chatgpt-token-sharing", label = "Sign in with ChatGPT")
    private val key = Method.Key(label = null)
    private val noAnswer: OpenCodeFormAnswer = emptyMap()

    private val openAI = OpenCodeIntegration(id = "openai", name = "OpenAI", methods = listOf(chatGPT, key), accounts = emptyList())

    private val anthropic = OpenCodeIntegration(
        id = "anthropic",
        name = "Anthropic",
        methods = listOf(key),
        accounts = listOf(account("anthropic", "Anthropic", "default", "cred_default")),
    )

    private val gpt = OpenCodeModel(modelID = "gpt-5", providerID = "openai", name = "GPT-5")
    private val claude = OpenCodeModel(modelID = "claude", providerID = "anthropic", name = "Claude")

    private fun account(integrationID: String, provider: String, label: String, credentialID: String) = OpenCodeAccount(
        integrationID = integrationID,
        provider = provider,
        label = label,
        method = OpenCodeAccount.Method.Key,
        credentialID = credentialID,
    )

    @Test fun savingAPIKeyRefreshesListAndNotifiesModelRefresh() = runTest {
        val submitted = Locked(listOf<Pair<String, String>>())
        val haptics = HapticsRecorder()
        val updatedOpenAI = openAI.copy(accounts = listOf(account("openai", "OpenAI", "OpenAI", "cred_openai")))
        val settings = SettingsFeature.State(
            server = server,
            path = listOf(SettingsPage.Connections),
            connections = State(server, integrations = listOf(openAI, anthropic), sheet = Sheet("openai", Step.Key(key, noAnswer))),
        )
        val store = TestStore(settings, SettingsFeature(), this) {
            this[HapticsClient] = haptics.client
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                connectIntegrationKey = { _, id, key, _ -> submitted.update { it + (id to key) } },
                integrations = { listOf(updatedOpenAI, anthropic) },
                modelCatalog = { _, _ -> OpenCodeModelCatalog(listOf(gpt, claude), null) },
            )
        }
        fun page(action: Action) = SettingsFeature.Action.Connections(action)
        fun SettingsFeature.State.page(update: (State) -> State) = copy(connections = connections?.let(update))

        store.send(page(Action.KeySubmitted("  sk-test-123  "))) {
            it.page { c -> c.withStep(Step.Key(key, noAnswer, isSubmitting = true)) }
        }
        store.receive(page(Action.ConnectFinished("openai", OpenCodeOAuthStatus.Complete))) {
            it.page { c -> c.withStep(Step.Connected()).copy(isLoading = true) }
        }
        store.receive(SettingsFeature.Action.Delegate(SettingsFeature.SettingsDelegate.ConnectionsChanged))
        store.receive(page(Action.Loaded(listOf(updatedOpenAI, anthropic)))) {
            it.page { c -> c.copy(isLoading = false, integrations = listOf(updatedOpenAI, anthropic)) }
        }
        store.receive(page(Action.ModelsLoaded("openai", listOf(gpt)))) {
            it.page { c -> c.withStep(Step.Connected(listOf(gpt))) }
        }

        store.send(page(Action.ModelPicked(gpt))) { it.page { c -> c.copy(sheet = null) } }
        store.receive(SettingsFeature.Action.Delegate(SettingsFeature.SettingsDelegate.ModelChosen(gpt)))
        store.finish()
        assertEquals(listOf("openai" to "sk-test-123"), submitted.value)
        assertEquals(listOf("tap", "success"), haptics.value)
    }

    @Test fun oauthFlowOpensBrowserPollsUntilCompleteAndCanBeCancelled() = runTest {
        val clock = TestClock()
        val opened = Locked(listOf<URI>())
        val polls = Locked(0)
        val cancelled = Locked(listOf<String>())
        val haptics = HapticsRecorder()
        val attempt = OpenCodeOAuthAttempt(
            attemptID = "att_1",
            url = URI("https://auth.openai.com/authorize"),
            instructions = "Complete sign-in in your browser.",
            mode = OpenCodeOAuthAttempt.Mode.Auto,
            paste = true,
        )
        val store = TestStore(State(server, integrations = listOf(openAI), sheet = Sheet("openai", Step.Methods)), ConnectionsFeature(), this) {
            this[Clock] = clock
            this[HapticsClient] = haptics.client
            this[OpenURLClient] = OpenURLClient { url -> opened.update { it + url } }
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                startIntegrationOAuthMethod = { _, id, methodID, _ ->
                    assertEquals("openai", id)
                    assertEquals("chatgpt-token-sharing", methodID)
                    attempt
                },
                integrationOAuthStatus = { _, _, _ ->
                    polls.update { it + 1 }
                    if (polls.value >= 2) OpenCodeOAuthStatus.Complete else OpenCodeOAuthStatus.Pending
                },
                cancelIntegrationOAuth = { _, _, attemptID -> cancelled.update { it + attemptID } },
                integrations = { listOf(openAI) },
                modelCatalog = { _, _ -> OpenCodeModelCatalog(emptyList(), null) },
            )
        }

        store.send(Action.MethodPicked(chatGPT)) { it.withStep(Step.Starting(chatGPT, noAnswer)) }
        store.receive(Action.SignInStarted("openai", chatGPT, attempt)) { it.withStep(Step.Browser(chatGPT, noAnswer, attempt)) }

        clock.advance(4.seconds)
        store.receive(Action.ConnectFinished("openai", OpenCodeOAuthStatus.Complete)) {
            it.withStep(Step.Connected()).copy(isLoading = true)
        }
        store.receive(Action.Loaded(listOf(openAI))) { it.copy(isLoading = false) }
        store.receive(Action.ModelsLoaded("openai", emptyList())) { it.withStep(Step.Connected(emptyList())) }
        store.finish()
        assertEquals(listOf(attempt.url), opened.value)
        assertTrue(cancelled.value.isEmpty())
        assertEquals(listOf("tap", "success"), haptics.value)
    }

    @Test fun cancellingSignInStopsPollingAndDeletesAttempt() = runTest {
        val clock = TestClock()
        val polls = Locked(0)
        val cancelled = Locked(listOf<String>())
        val attempt = OpenCodeOAuthAttempt(
            attemptID = "att_cancel",
            url = URI("https://opencode.ai/console/device"),
            instructions = "Enter code: ABCD-1234",
            mode = OpenCodeOAuthAttempt.Mode.Auto,
        )
        val store = TestStore(State(server, integrations = listOf(openAI), sheet = Sheet("openai", Step.Methods)), ConnectionsFeature(), this) {
            this[Clock] = clock
            this[HapticsClient] = HapticsRecorder().client
            this[OpenURLClient] = OpenURLClient { }
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                startIntegrationOAuthMethod = { _, _, _, _ -> attempt },
                integrationOAuthStatus = { _, _, _ ->
                    polls.update { it + 1 }
                    OpenCodeOAuthStatus.Pending
                },
                cancelIntegrationOAuth = { _, _, id -> cancelled.update { it + id } },
            )
        }

        store.send(Action.MethodPicked(chatGPT)) { it.withStep(Step.Starting(chatGPT, noAnswer)) }
        store.receive(Action.SignInStarted("openai", chatGPT, attempt)) { it.withStep(Step.Browser(chatGPT, noAnswer, attempt)) }
        assertEquals("ABCD-1234", attempt.deviceCode)
        clock.advance(2.seconds)
        store.send(Action.BackTapped) { it.withStep(Step.Methods) }
        val pollsAtCancel = polls.value
        clock.advance(30.seconds)
        store.finish()
        assertEquals(pollsAtCancel, polls.value)
        assertEquals(listOf("att_cancel"), cancelled.value)
    }

    @Test fun dismissingSheetWhileOAuthStartsDeletesOrphanedAttemptWithoutOpeningBrowser() = runTest {
        val opened = Locked(listOf<URI>())
        val cancelled = Locked(listOf<String>())
        val startGate = CompletableDeferred<Unit>()
        val attempt = OpenCodeOAuthAttempt(
            attemptID = "att_orphan",
            url = URI("https://auth.openai.com/authorize"),
            instructions = "",
            mode = OpenCodeOAuthAttempt.Mode.Auto,
        )
        val store = TestStore(State(server, integrations = listOf(openAI), sheet = Sheet("openai", Step.Methods)), ConnectionsFeature(), this) {
            this[HapticsClient] = HapticsRecorder().client
            this[OpenURLClient] = OpenURLClient { url -> opened.update { it + url } }
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                startIntegrationOAuthMethod = { _, _, _, _ ->
                    startGate.await()
                    attempt
                },
                cancelIntegrationOAuth = { _, _, id -> cancelled.update { it + id } },
            )
        }

        store.send(Action.MethodPicked(chatGPT)) { it.withStep(Step.Starting(chatGPT, noAnswer)) }
        store.send(Action.SheetDismissed) { it.copy(sheet = null) }
        startGate.complete(Unit)
        store.finish()
        assertTrue(opened.value.isEmpty())

        // A sign-in that started just as the sheet closed is dropped on the server, and no page opens.
        store.send(Action.SignInStarted("openai", chatGPT, attempt))
        store.finish()
        assertTrue(opened.value.isEmpty())
        assertEquals(listOf("att_orphan"), cancelled.value)
    }

    @Test fun failedCodeSubmitKeepsSignInAliveForRetry() = runTest {
        val attempt = OpenCodeOAuthAttempt(
            attemptID = "att_code",
            url = URI("https://example.com/oauth"),
            instructions = "Paste the code.",
            mode = OpenCodeOAuthAttempt.Mode.Code,
        )
        val code = Step.Code(chatGPT, noAnswer, attempt)
        var rejects = true
        val store = TestStore(State(server, integrations = listOf(openAI), sheet = Sheet("openai", code)), ConnectionsFeature(), this) {
            this[HapticsClient] = HapticsRecorder().client
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                completeIntegrationOAuth = { _, _, _, _ -> if (rejects) throw OpenCodeClientError("Invalid code") },
                integrationOAuthStatus = { _, _, _ -> OpenCodeOAuthStatus.Failed("Invalid code") },
            )
        }

        store.send(Action.CodeSubmitted("bad-code")) { it.withStep(code.copy(isSubmitting = true)) }
        store.receive(Action.CodeRejected("att_code", "Invalid code")) { it.withStep(code.copy(error = "Invalid code")) }

        rejects = false
        store.send(Action.CodeSubmitted("good-code")) { it.withStep(code.copy(isSubmitting = true)) }
        store.receive(Action.ConnectFinished("openai", OpenCodeOAuthStatus.Failed("Invalid code"))) {
            it.withStep(Step.Failed(chatGPT, noAnswer, "Invalid code"))
        }
        store.finish()
    }

    @Test fun methodQuestionsAreAskedOneAtATimeAndSentWithTheSignIn() = runTest {
        val fields = listOf(
            OpenCodeFormField(key = "client", type = OpenCodeFormFieldType.String, hidden = true, defaultValue = OpenCodeFormValue.Str("phone")),
            OpenCodeFormField(
                key = "deploymentType",
                type = OpenCodeFormFieldType.String,
                title = "Select GitHub deployment type",
                required = true,
                options = listOf(OpenCodeFormOption("github.com", "GitHub.com"), OpenCodeFormOption("enterprise", "GitHub Enterprise")),
            ),
            OpenCodeFormField(
                key = "enterpriseUrl",
                type = OpenCodeFormFieldType.String,
                required = true,
                `when` = listOf(OpenCodeFormCondition(key = "deploymentType", op = OpenCodeFormCondition.Operation.Eq, value = OpenCodeFormValue.Str("enterprise"))),
            ),
        )
        val device = Method.OAuth(id = "device", label = "Login with GitHub Copilot", form = fields)
        val copilot = OpenCodeIntegration(id = "github-copilot", name = "GitHub Copilot", methods = listOf(device), accounts = emptyList())
        val attempt = OpenCodeOAuthAttempt(
            attemptID = "att_copilot",
            url = URI("https://github.com/login/device"),
            instructions = "Enter code: 1A2B-3C4D",
            mode = OpenCodeOAuthAttempt.Mode.Code,
        )
        val answers = Locked(listOf<OpenCodeFormAnswer>())
        val cancelled = Locked(listOf<String>())
        val opened = Locked(listOf<URI>())
        val store = TestStore(State(server, integrations = listOf(copilot)), ConnectionsFeature(), this) {
            this[HapticsClient] = HapticsRecorder().client
            this[OpenURLClient] = OpenURLClient { url -> opened.update { it + url } }
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                startIntegrationOAuthMethod = { _, _, _, answer ->
                    answers.update { it + answer }
                    attempt
                },
                cancelIntegrationOAuth = { _, _, id -> cancelled.update { it + id } },
            )
        }

        // The only method is chosen for you, and the hidden field is answered with its default.
        val first = ConnectForm.start(fields)
        assertEquals("deploymentType", first.current?.key)
        assertEquals(mapOf("client" to OpenCodeFormValue.Str("phone")), first.answer)
        store.send(Action.ProviderTapped("github-copilot")) { it.copy(sheet = Sheet("github-copilot", Step.Form(device, first))) }
        store.send(Action.FormAnswered(null)) { it.withStep(Step.Form(device, first, error = fields[1].validationError(null))) }

        val enterprise = first.answering(OpenCodeFormValue.Str("enterprise"))
        assertEquals("enterpriseUrl", enterprise.current?.key)
        store.send(Action.FormAnswered(OpenCodeFormValue.Str("enterprise"))) { it.withStep(Step.Form(device, enterprise)) }
        // Back shows the question again with the answer that was given.
        val again = first.copy(answer = enterprise.answer)
        store.send(Action.BackTapped) { it.withStep(Step.Form(device, again)) }

        // GitHub.com has no address to ask for, so the sign-in starts.
        val answer = mapOf("client" to OpenCodeFormValue.Str("phone"), "deploymentType" to OpenCodeFormValue.Str("github.com"))
        store.send(Action.FormAnswered(OpenCodeFormValue.Str("github.com"))) { it.withStep(Step.Starting(device, answer)) }
        store.receive(Action.SignInStarted("github-copilot", device, attempt)) { it.withStep(Step.Code(device, answer, attempt)) }
        assertEquals(listOf(answer), answers.value)
        assertEquals(listOf(attempt.url), opened.value)

        // Back from the sign-in gives it up and returns to the last question.
        store.send(Action.BackTapped) { it.withStep(Step.Form(device, first.copy(answer = answer))) }
        store.send(Action.SheetDismissed) { it.copy(sheet = null) }
        store.finish()
        assertEquals(listOf("att_copilot"), cancelled.value)
    }

    @Test fun loginOnTheServerIsConfirmedFirstAndCanBeTriedAgain() = runTest {
        val profile = Method.External(id = "claude-code", label = "Claude Code login")
        val claudeAgent = OpenCodeIntegration(id = "claude-agent", name = "Claude Agent", methods = listOf(profile), accounts = emptyList())
        var signedIn = false
        val saved = OpenCodeAccount("claude-agent", "Claude Agent", "", OpenCodeAccount.Method.External, credentialID = "cred_1")
        val removed = Locked(emptyList<String>())
        val store = TestStore(State(server, integrations = listOf(claudeAgent)), ConnectionsFeature(), this) {
            this[HapticsClient] = HapticsRecorder().client
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                connectIntegrationExternal = { _, _, _, _ -> },
                integrations = {
                    val account = if (signedIn) saved else saved.copy(problem = "Claude Code is not signed in")
                    listOf(claudeAgent.copy(accounts = listOf(account)))
                },
                removeCredential = { _, id -> removed.update { it + id } },
                modelCatalog = { _, _ -> OpenCodeModelCatalog(emptyList(), null) },
            )
        }

        store.send(Action.ProviderTapped("claude-agent")) { it.copy(sheet = Sheet("claude-agent", Step.Confirm(profile, noAnswer))) }
        store.send(Action.ConfirmTapped) { it.withStep(Step.Starting(profile, noAnswer)) }
        store.receive(Action.ConnectFinished("claude-agent", OpenCodeOAuthStatus.Failed("Claude Code is not signed in"))) {
            it.withStep(Step.Failed(profile, noAnswer, "Claude Code is not signed in"))
        }

        assertEquals(listOf("cred_1"), removed.value)

        signedIn = true
        store.send(Action.RetryTapped) { it.withStep(Step.Starting(profile, noAnswer)) }
        store.receive(Action.ConnectFinished("claude-agent", OpenCodeOAuthStatus.Complete)) {
            it.withStep(Step.Connected()).copy(isLoading = true)
        }
        val connected = listOf(claudeAgent.copy(accounts = listOf(saved)))
        store.receive(Action.Loaded(connected)) { it.copy(isLoading = false, integrations = connected) }
        assertEquals(listOf("cred_1"), removed.value)
        store.receive(Action.ModelsLoaded("claude-agent", emptyList())) { it.withStep(Step.Connected(emptyList())) }
        store.finish()
    }

    @Test fun loginCommandShowsWhatItPrintsUntilItFinishes() = runTest {
        val clock = TestClock()
        val login = Method.Command(id = "login", label = "Log in", command = listOf("acme", "login"))
        val acme = OpenCodeIntegration(id = "acme", name = "acme.dev", methods = listOf(login), accounts = emptyList())
        val polls = Locked(0)
        val store = TestStore(State(server, integrations = listOf(acme)), ConnectionsFeature(), this) {
            this[Clock] = clock
            this[HapticsClient] = HapticsRecorder().client
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                startIntegrationCommand = { _, _, _ -> "cmd_1" },
                integrationCommandStatus = { _, _, _ ->
                    polls.update { it + 1 }
                    if (polls.value >= 2) OpenCodeCommandStatus(OpenCodeOAuthStatus.Complete, "") else OpenCodeCommandStatus(OpenCodeOAuthStatus.Pending, "Open acme.dev/device")
                },
                integrations = { listOf(acme) },
                modelCatalog = { _, _ -> OpenCodeModelCatalog(emptyList(), null) },
            )
        }

        store.send(Action.ProviderTapped("acme")) { it.copy(sheet = Sheet("acme", Step.Confirm(login, noAnswer))) }
        store.send(Action.ConfirmTapped) { it.withStep(Step.Starting(login, noAnswer)) }
        store.receive(Action.CommandStarted("acme", login, "cmd_1")) { it.withStep(Step.Command(login, "cmd_1")) }
        store.receive(Action.CommandPrinted("cmd_1", "Open acme.dev/device")) { it.withStep(Step.Command(login, "cmd_1", "Open acme.dev/device")) }

        clock.advance(2.seconds)
        store.receive(Action.ConnectFinished("acme", OpenCodeOAuthStatus.Complete)) { it.withStep(Step.Connected()).copy(isLoading = true) }
        store.receive(Action.Loaded(listOf(acme))) { it.copy(isLoading = false) }
        store.receive(Action.ModelsLoaded("acme", emptyList())) { it.withStep(Step.Connected(emptyList())) }
        store.finish()
    }

    @Test fun accountsAreSwitchedRenamedAndRemoved() = runTest {
        val work = account("anthropic", "Anthropic", "Work", "cred_work")
        val home = account("anthropic", "Anthropic", "Home", "cred_home")
        val accounts = Locked(listOf(work, home))
        val calls = Locked(listOf<String>())
        fun listed() = listOf(anthropic.copy(accounts = accounts.value))
        val store = TestStore(State(server, integrations = listed()), ConnectionsFeature(), this) {
            this[HapticsClient] = HapticsRecorder().client
            this[OpenCodeClient] = OpenCodeClient.testValue.copy(
                activateCredential = { _, id ->
                    calls.update { it + "activate $id" }
                    accounts.update { all -> all.sortedBy { it.credentialID != id } }
                },
                renameCredential = { _, id, label ->
                    calls.update { it + "rename $id $label" }
                    accounts.update { all -> all.map { if (it.credentialID == id) it.copy(label = label) else it } }
                },
                removeCredential = { _, id ->
                    calls.update { it + "remove $id" }
                    accounts.update { all -> all.filter { it.credentialID != id } }
                },
                integrations = { listed() },
            )
        }
        suspend fun changed() {
            store.receive(Action.AccountChanged(null)) { it.withStep(Step.Accounts()).copy(isLoading = true) }
            store.receive(Action.Loaded(listed())) { it.copy(isLoading = false, integrations = listed()) }
        }

        store.send(Action.ProviderTapped("anthropic")) { it.copy(sheet = Sheet("anthropic", Step.Accounts())) }
        // The account in use is already active.
        store.send(Action.AccountTapped("cred_work"))
        store.send(Action.AccountTapped("cred_home")) { it.withStep(Step.Accounts(busyCredentialID = "cred_home")) }
        changed()
        assertEquals("cred_home", store.state.integration("anthropic")?.activeCredentialID)

        store.send(Action.RenameTapped("cred_work")) { it.withStep(Step.Accounts(editing = Editing.Renaming("cred_work"))) }
        store.send(Action.RenameSubmitted("  Office  ")) {
            it.withStep(Step.Accounts(editing = Editing.Renaming("cred_work"), busyCredentialID = "cred_work"))
        }
        changed()

        for (id in listOf("cred_work", "cred_home")) {
            store.send(Action.RemoveTapped(id)) { it.withStep(Step.Accounts(editing = Editing.Removing(id))) }
            store.send(Action.RemoveConfirmed) { it.withStep(Step.Accounts(editing = Editing.Removing(id), busyCredentialID = id)) }
            store.receive(Action.AccountChanged(null)) { it.withStep(Step.Accounts()).copy(isLoading = true) }
            // With its last account gone the provider has nothing left to manage, so the sheet closes.
            store.receive(Action.Loaded(listed())) {
                it.copy(isLoading = false, integrations = listed(), sheet = if (accounts.value.isEmpty()) null else it.sheet)
            }
        }
        store.finish()
        assertEquals(listOf("activate cred_home", "rename cred_work Office", "remove cred_work", "remove cred_home"), calls.value)
    }
}