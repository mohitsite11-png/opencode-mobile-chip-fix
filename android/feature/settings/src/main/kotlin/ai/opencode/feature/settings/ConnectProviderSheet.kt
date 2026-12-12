package ai.opencode.feature.settings

import ai.opencode.core.R as CoreR
import ai.opencode.core.diagnostics.HidesFromScreenshots
import ai.opencode.core.ui.OpenCodeButtonRole
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodePrimaryButton
import ai.opencode.core.ui.OpenCodeRadius
import ai.opencode.core.ui.OpenCodeSecondaryButton
import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeSheetHandle
import ai.opencode.core.ui.OpenCodeTextField
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.ThisDevice
import ai.opencode.feature.settings.ConnectionsFeature.Action
import ai.opencode.feature.settings.ConnectionsFeature.Editing
import ai.opencode.feature.settings.ConnectionsFeature.Step
import ai.opencode.feature.settings.serverdetails.TrayHeader
import ai.opencode.feature.settings.serverdetails.methodTitle
import ai.opencode.server.friendlyName
import ai.opencode.server.model.OpenCodeAccount
import ai.opencode.server.model.OpenCodeFormField
import ai.opencode.server.model.OpenCodeFormValue
import ai.opencode.server.model.OpenCodeIntegration
import ai.opencode.server.model.OpenCodeIntegration.Method
import ai.opencode.server.model.OpenCodeModel
import ai.opencode.server.model.OpenCodeOAuthAttempt
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.IconButton
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import ai.opencode.server.model.OpenCodeFormFieldType
import androidx.activity.compose.BackHandler

/** The sheet over Connections and Add Provider: a provider's accounts, or connecting it one step at a time. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ConnectProviderSheet(state: ConnectionsFeature.State, send: (Action) -> Unit) {
    val sheet = state.sheet ?: return
    val integration = state.integration(sheet.integrationID) ?: return
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val scope = rememberCoroutineScope()
    val dismiss = { send(Action.SheetDismissed) }
    val step = sheet.step
    val title = if (step is Step.Accounts || step is Step.Connected) integration.name else stringResource(R.string.settings_connections_connect_title, integration.name)
    val back: (() -> Unit)? = if (state.canGoBack) ({ send(Action.BackTapped) }) else null
    ModalBottomSheet(
        onDismissRequest = dismiss,
        sheetState = sheetState,
        containerColor = OpenCodeTheme.colors.groupedCanvas,
        dragHandle = { OpenCodeSheetHandle() },
        shape = OpenCodeShape.sheetTop,
    ) {
        BackHandler(enabled = back != null) { back?.invoke() }
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(bottom = 24.dp)) {
            TrayHeader(
                title = title,
                subtitle = null,
                onClose = { scope.launch { sheetState.hide() }.invokeOnCompletion { dismiss() } },
                onBack = back,
            )
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                when (step) {
                    is Step.Accounts -> AccountsStep(state, integration, step, send)
                    Step.Methods -> MethodsStep(state, integration, send)
                    is Step.Form -> FormStep(step, send)
                    is Step.Key -> KeyStep(state, integration, step, send)
                    is Step.Confirm -> ConfirmStep(state, integration, step, send)
                    is Step.Starting -> Waiting(stringResource(R.string.settings_connections_connecting))
                    is Step.Browser -> BrowserStep(integration, step, send)
                    is Step.Code -> CodeStep(integration, step, send)
                    is Step.Command -> CommandStep(step, send)
                    is Step.Failed -> {
                        StatusLine(SFSymbol.ExclamationmarkCircleFill, OpenCodeTheme.colors.danger, step.message)
                        OpenCodePrimaryButton(stringResource(CoreR.string.common_try_again), onClick = { send(Action.RetryTapped) }, modifier = Modifier.fillMaxWidth())
                    }
                    is Step.Connected -> ConnectedStep(state, integration, step, send)
                }
            }
        }
    }
}

// Shared pieces

@Composable
private fun Body(text: String) {
    SelectionContainer {
        Text(text, style = OpenCodeTextStyles.footnote, color = OpenCodeTheme.colors.secondaryText)
    }
}

@Composable
private fun StatusLine(symbol: SFSymbol, color: Color, text: String) {
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
        OpenCodeIcon(symbol, contentDescription = null, size = 16.dp, tint = color)
        SelectionContainer {
            Text(text, style = OpenCodeTextStyles.footnote.copy(fontWeight = FontWeight.Medium), color = color)
        }
    }
}

@Composable
private fun ErrorLine(message: String?) {
    if (message != null) StatusLine(SFSymbol.ExclamationmarkCircleFill, OpenCodeTheme.colors.danger, message)
}

@Composable
private fun Waiting(text: String) {
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
        Text(text, style = SettingsText.title, color = OpenCodeTheme.colors.text)
    }
}

/** The grouped card the sheet's rows sit on. */
@Composable
private fun Card(content: @Composable ColumnScope.() -> Unit) {
    Column(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(OpenCodeRadius.card)).background(OpenCodeTheme.colors.groupedCard),
        content = content,
    )
}

@Composable
private fun BusyButton(title: String, busy: Boolean, enabled: Boolean, onClick: () -> Unit) {
    OpenCodePrimaryButton(onClick = onClick, modifier = Modifier.fillMaxWidth(), enabled = enabled && !busy) {
        if (busy) CircularProgressIndicator(Modifier.padding(end = 8.dp).size(16.dp), strokeWidth = 2.dp)
        Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** Text to read or copy as it is: a command, a confirmation code, a command's output. */
@Composable
private fun CodeBox(text: String, caption: String?, send: (Action) -> Unit, copies: Boolean = true) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (caption != null) Text(caption, style = OpenCodeTextStyles.caption1, color = OpenCodeTheme.colors.secondaryText)
        Row(
            Modifier.fillMaxWidth().clip(RoundedCornerShape(OpenCodeRadius.card)).background(OpenCodeTheme.colors.groupedCard).padding(start = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            SelectionContainer(Modifier.weight(1f).padding(vertical = 12.dp)) {
                Text(text, style = OpenCodeTextStyles.footnote.copy(fontFamily = FontFamily.Monospace), color = OpenCodeTheme.colors.text)
            }
            if (copies) {
                IconButton(onClick = { send(Action.CopyTapped(text)) }) {
                    OpenCodeIcon(SFSymbol.DocOnDoc, contentDescription = stringResource(R.string.settings_connections_copy), size = 18.dp)
                }
            } else {
                Box(Modifier.size(12.dp))
            }
        }
    }
}

/** A row that is picked from a list: a radio or check mark, a title and an optional description. */
@Composable
private fun PickRow(title: String, description: String?, picked: Boolean, onClick: () -> Unit, several: Boolean = false, trailing: @Composable () -> Unit = {}) {
    val symbol = when {
        several -> if (picked) SFSymbol.CheckmarkSquareFill else SFSymbol.Square
        else -> if (picked) SFSymbol.CheckmarkCircleFill else SFSymbol.Circle
    }
    SettingsRowFrame(onClick = onClick) {
        OpenCodeIcon(
            symbol,
            contentDescription = null,
            size = 22.dp,
            tint = if (picked) SettingsTint.Green.color() else OpenCodeTheme.colors.secondaryText,
        )
        SettingsRowText(title, description, Modifier.weight(1f))
        trailing()
    }
}

// Accounts

@Composable
private fun AccountsStep(state: ConnectionsFeature.State, integration: OpenCodeIntegration, step: Step.Accounts, send: (Action) -> Unit) {
    val accounts = integration.accounts.sortedBy { it.label.lowercase() }
    val busy = step.busyCredentialID != null
    when (val editing = step.editing) {
        is Editing.Renaming -> {
            val account = accounts.firstOrNull { it.credentialID == editing.credentialID } ?: return
            var label by remember(editing.credentialID) { mutableStateOf(account.label) }
            OpenCodeTextField(
                value = label,
                onValueChange = { label = it },
                modifier = Modifier.fillMaxWidth(),
                label = stringResource(R.string.settings_connections_rename_label),
                singleLine = true,
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { send(Action.RenameSubmitted(label)) }),
            )
            ErrorLine(step.error)
            BusyButton(stringResource(R.string.settings_connections_save), busy, label.isNotBlank() && label.trim() != account.label) {
                send(Action.RenameSubmitted(label))
            }
        }
        is Editing.Removing -> {
            val account = accounts.firstOrNull { it.credentialID == editing.credentialID } ?: return
            val identity = account.identity
            Text(
                if (identity != null) {
                    stringResource(R.string.settings_connections_sign_out_title, identity)
                } else {
                    stringResource(R.string.settings_connections_remove_title, accountName(account))
                },
                style = SettingsText.title,
                color = OpenCodeTheme.colors.text,
            )
            Body(stringResource(R.string.settings_connections_remove_description, integration.name, state.server.friendlyName))
            ErrorLine(step.error)
            OpenCodePrimaryButton(
                stringResource(R.string.settings_connections_remove),
                onClick = { send(Action.RemoveConfirmed) },
                modifier = Modifier.fillMaxWidth(),
                enabled = !busy,
                role = OpenCodeButtonRole.Destructive,
            )
            OpenCodeSecondaryButton(stringResource(R.string.settings_connections_cancel), onClick = { send(Action.BackTapped) }, modifier = Modifier.fillMaxWidth())
        }
        null -> {
            Text(stringResource(R.string.settings_connections_accounts_header), style = OpenCodeTextStyles.footnote, color = OpenCodeTheme.colors.secondaryText)
            Card {
                accounts.forEachIndexed { index, account ->
                    if (index > 0) SettingsDivider(inset = true)
                    AccountRow(integration, account, step, send)
                }
            }
            ErrorLine(step.error)
            if (integration.methods.isNotEmpty() && accounts.none { it.identity != null }) {
                OpenCodeSecondaryButton(
                    stringResource(R.string.settings_connections_add_account),
                    onClick = { send(Action.AddAccountTapped) },
                    modifier = Modifier.fillMaxWidth(),
                    enabled = !busy,
                )
            }
        }
    }
}

@Composable
private fun AccountRow(integration: OpenCodeIntegration, account: OpenCodeAccount, step: Step.Accounts, send: (Action) -> Unit) {
    val credentialID = account.credentialID
    val name = accountName(account)
    val detail = if (account.problem != null) stringResource(R.string.settings_connections_needs_sign_in) else account.methodTitle
    if (credentialID == null) {
        SettingsRowFrame {
            SettingsRowText(name, detail, Modifier.weight(1f))
        }
        return
    }
    PickRow(name, detail, picked = credentialID == integration.activeCredentialID, onClick = { send(Action.AccountTapped(credentialID)) }) {
        if (step.busyCredentialID == credentialID) {
            CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
        }
        var menuShown by remember { mutableStateOf(false) }
        Box {
            IconButton(onClick = { menuShown = true }, modifier = Modifier.size(40.dp)) {
                OpenCodeIcon(SFSymbol.Ellipsis, contentDescription = stringResource(R.string.settings_connections_account_options, name), size = 20.dp)
            }
            DropdownMenu(expanded = menuShown, onDismissRequest = { menuShown = false }) {
                if (account.identity == null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.settings_connections_rename)) },
                        leadingIcon = { OpenCodeIcon(SFSymbol.Pencil, contentDescription = null) },
                        onClick = {
                            menuShown = false
                            send(Action.RenameTapped(credentialID))
                        },
                    )
                }
                val red = OpenCodeTheme.colors.destructive
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.settings_connections_remove), color = red) },
                    leadingIcon = { OpenCodeIcon(SFSymbol.Trash, contentDescription = null, tint = red) },
                    onClick = {
                        menuShown = false
                        send(Action.RemoveTapped(credentialID))
                    },
                )
            }
        }
    }
}

// Choosing a method and answering its questions

@Composable
private fun methodTitle(method: Method): String = method.label ?: stringResource(R.string.settings_connections_api_key)

@Composable
private fun MethodsStep(state: ConnectionsFeature.State, integration: OpenCodeIntegration, send: (Action) -> Unit) {
    if (integration.methods.isEmpty()) {
        Body(stringResource(R.string.settings_connections_environment_only, integration.name, state.server.friendlyName, ThisDevice.name))
        return
    }
    Body(stringResource(R.string.settings_connections_methods_description, integration.name))
    Card {
        integration.methods.forEachIndexed { index, method ->
            if (index > 0) SettingsDivider()
            SettingsRowFrame(onClick = { send(Action.MethodPicked(method)) }) {
                SettingsRowText(methodTitle(method), null, Modifier.weight(1f))
                OpenCodeIcon(SFSymbol.ChevronRight, contentDescription = null, size = 16.dp, tint = OpenCodeTheme.colors.secondaryText)
            }
        }
    }
}

@Composable
private fun FormStep(step: Step.Form, send: (Action) -> Unit) {
    val field = step.form.current ?: return
    val continueTitle = stringResource(R.string.settings_connections_continue)
    val options = field.options.orEmpty()
    // An answer given before going back shows again.
    val given = step.form.answer[field.key] ?: field.defaultValue
    Text(field.title ?: field.url ?: field.key, style = SettingsText.title, color = OpenCodeTheme.colors.text)
    field.description?.let { Body(it) }
    when {
        field.type == OpenCodeFormFieldType.External -> {
            OpenCodePrimaryButton(stringResource(R.string.settings_connections_form_open_link), onClick = { send(Action.FormLinkTapped) }, modifier = Modifier.fillMaxWidth())
            ErrorLine(step.error)
            OpenCodeSecondaryButton(
                stringResource(R.string.settings_connections_form_finished),
                onClick = { send(Action.FormAnswered(OpenCodeFormValue.Boolean(true))) },
                modifier = Modifier.fillMaxWidth(),
            )
        }
        field.type == OpenCodeFormFieldType.Multiselect -> {
            var picked by remember(field.key) { mutableStateOf((given as? OpenCodeFormValue.Strings)?.values.orEmpty().toSet()) }
            Card {
                options.forEachIndexed { index, option ->
                    if (index > 0) SettingsDivider(inset = true)
                    PickRow(option.label, option.description, option.value in picked, several = true, onClick = {
                        picked = if (option.value in picked) picked - option.value else picked + option.value
                    })
                }
            }
            ErrorLine(step.error)
            OpenCodePrimaryButton(
                continueTitle,
                onClick = { send(Action.FormAnswered(OpenCodeFormValue.Strings(options.map { it.value }.filter { it in picked }))) },
                modifier = Modifier.fillMaxWidth(),
                enabled = picked.isNotEmpty(),
            )
            SkipButton(field, send)
        }
        field.type == OpenCodeFormFieldType.Boolean -> {
            val default = (field.defaultValue as? OpenCodeFormValue.Boolean)?.value
            var picked by remember(field.key) { mutableStateOf((given as? OpenCodeFormValue.Boolean)?.value) }
            // The default leads, as the desktop app lists it.
            val choices = if (default == false) listOf(false, true) else listOf(true, false)
            Card {
                choices.forEachIndexed { index, choice ->
                    if (index > 0) SettingsDivider(inset = true)
                    val title = stringResource(if (choice) R.string.settings_connections_form_yes else R.string.settings_connections_form_no)
                    PickRow(title, null, picked == choice, onClick = { picked = choice })
                }
            }
            ErrorLine(step.error)
            OpenCodePrimaryButton(
                continueTitle,
                onClick = { send(Action.FormAnswered(picked?.let { OpenCodeFormValue.Boolean(it) })) },
                modifier = Modifier.fillMaxWidth(),
                enabled = picked != null,
            )
            SkipButton(field, send)
        }
        options.isNotEmpty() -> {
            val chosen = (given as? OpenCodeFormValue.Str)?.value
            val isOption = options.any { it.value == chosen }
            var picked by remember(field.key) { mutableStateOf(if (isOption) chosen else null) }
            var other by remember(field.key) { mutableStateOf(if (isOption) "" else chosen.orEmpty()) }
            Card {
                options.forEachIndexed { index, option ->
                    if (index > 0) SettingsDivider(inset = true)
                    PickRow(option.label, option.description, picked == option.value && other.isBlank(), onClick = {
                        picked = option.value
                        other = ""
                    })
                }
            }
            if (field.custom == true) {
                OpenCodeTextField(
                    value = other,
                    onValueChange = { other = it },
                    modifier = Modifier.fillMaxWidth(),
                    label = stringResource(R.string.settings_connections_form_other),
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false),
                )
            }
            ErrorLine(step.error)
            val answer = other.trim().ifEmpty { picked }
            OpenCodePrimaryButton(
                continueTitle,
                onClick = { send(Action.FormAnswered(answer?.let { OpenCodeFormValue.Str(it) })) },
                modifier = Modifier.fillMaxWidth(),
                enabled = answer != null,
            )
            SkipButton(field, send)
        }
        else -> {
            val default = when (val value = given) {
                is OpenCodeFormValue.Str -> value.value
                is OpenCodeFormValue.Number -> if (value.value % 1.0 == 0.0) value.value.toLong().toString() else value.value.toString()
                else -> ""
            }
            var text by remember(field.key) { mutableStateOf(default) }
            val submit = { send(Action.FormAnswered(OpenCodeFormValue.Str(text))) }
            OpenCodeTextField(
                value = text,
                onValueChange = { text = it },
                modifier = Modifier.fillMaxWidth(),
                placeholder = field.placeholder,
                singleLine = true,
                keyboardOptions = KeyboardOptions(
                    capitalization = KeyboardCapitalization.None,
                    autoCorrectEnabled = false,
                    keyboardType = when (field.type) {
                        OpenCodeFormFieldType.Integer -> KeyboardType.Number
                        OpenCodeFormFieldType.Number -> KeyboardType.Decimal
                        else -> KeyboardType.Text
                    },
                    imeAction = ImeAction.Done,
                ),
                keyboardActions = KeyboardActions(onDone = { submit() }),
            )
            ErrorLine(step.error)
            OpenCodePrimaryButton(continueTitle, onClick = submit, modifier = Modifier.fillMaxWidth(), enabled = text.isNotBlank())
            SkipButton(field, send)
        }
    }
}

@Composable
private fun SkipButton(field: OpenCodeFormField, send: (Action) -> Unit) {
    if (field.required == true) return
    OpenCodeSecondaryButton(stringResource(R.string.settings_connections_skip), onClick = { send(Action.FormAnswered(null)) }, modifier = Modifier.fillMaxWidth())
}
// The method's own step

@Composable
private fun KeyStep(state: ConnectionsFeature.State, integration: OpenCodeIntegration, step: Step.Key, send: (Action) -> Unit) {
    // The key is a credential: it is never saved with the page's state, and screenshots leave it out.
    var key by remember { mutableStateOf("") }
    HidesFromScreenshots()
    val submit = { send(Action.KeySubmitted(key)) }
    Body(stringResource(R.string.settings_connections_key_description, integration.name))
    OpenCodeTextField(
        value = key,
        onValueChange = { key = it },
        modifier = Modifier.fillMaxWidth(),
        label = step.method.label ?: stringResource(R.string.settings_connections_key_label, integration.name),
        singleLine = true,
        visualTransformation = PasswordVisualTransformation(),
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false, imeAction = ImeAction.Done),
        keyboardActions = KeyboardActions(onDone = { submit() }),
    )
    ErrorLine(step.error)
    BusyButton(stringResource(R.string.settings_connections_continue), step.isSubmitting, key.isNotBlank(), submit)
    SettingsFooterText(stringResource(R.string.settings_connections_key_footer, state.server.friendlyName, ThisDevice.name))
}

@Composable
private fun ConfirmStep(state: ConnectionsFeature.State, integration: OpenCodeIntegration, step: Step.Confirm, send: (Action) -> Unit) {
    val server = state.server.friendlyName
    val method = step.method
    if (integration.id != "claude-agent") Text(methodTitle(method), style = SettingsText.title, color = OpenCodeTheme.colors.text)
    if (method is Method.Command) {
        Body(stringResource(R.string.settings_connections_command_note, server))
        val command = method.command.joinToString(" ") { if (it.any(Char::isWhitespace)) "'$it'" else it }
        CodeBox(command, stringResource(R.string.settings_connections_run_on, server), send)
        OpenCodePrimaryButton(stringResource(R.string.settings_connections_run_command), onClick = { send(Action.ConfirmTapped) }, modifier = Modifier.fillMaxWidth())
        return
    }
    if (integration.id == "claude-agent") {
        Body(stringResource(R.string.settings_connections_claude_description, server))
        CodeBox("claude auth login", stringResource(R.string.settings_connections_run_on, server), send)
    }
    OpenCodePrimaryButton(stringResource(R.string.settings_connections_connect), onClick = { send(Action.ConfirmTapped) }, modifier = Modifier.fillMaxWidth())
    SettingsFooterText(stringResource(R.string.settings_connections_external_note, server))
}

@Composable
private fun SignInNotes(attempt: OpenCodeOAuthAttempt, send: (Action) -> Unit) {
    if (attempt.notice.isNotEmpty()) Body(attempt.notice)
    val code = attempt.deviceCode
    if (code != null) {
        CodeBox(code, stringResource(R.string.settings_connections_device_code), send)
    } else if (attempt.instructions.isNotEmpty()) {
        Body(attempt.instructions)
    }
}

@Composable
private fun BrowserStep(integration: OpenCodeIntegration, step: Step.Browser, send: (Action) -> Unit) {
    val attempt = step.attempt
    var address by remember(attempt.attemptID) { mutableStateOf("") }
    HidesFromScreenshots(shown = attempt.paste)
    Body(stringResource(R.string.settings_connections_browser_description, integration.name))
    SignInNotes(attempt, send)
    Waiting(stringResource(R.string.settings_connections_waiting))
    OpenCodeSecondaryButton(stringResource(R.string.settings_connections_open_browser), onClick = { send(Action.OpenBrowserTapped) }, modifier = Modifier.fillMaxWidth())
    if (attempt.paste) {
        val locked = step.isSubmittingPaste || step.pasteAccepted
        Body(stringResource(R.string.settings_connections_paste_header))
        OpenCodeTextField(
            value = address,
            onValueChange = { address = it },
            modifier = Modifier.fillMaxWidth(),
            label = stringResource(R.string.settings_connections_paste_label),
            enabled = !locked,
            singleLine = true,
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Uri),
        )
        ErrorLine(step.error)
        OpenCodeSecondaryButton(
            stringResource(R.string.settings_connections_continue),
            onClick = { send(Action.CodeSubmitted(address)) },
            modifier = Modifier.fillMaxWidth(),
            enabled = address.isNotBlank() && !locked,
        )
    }
    OpenCodeSecondaryButton(
        stringResource(R.string.settings_connections_cancel),
        onClick = { send(Action.BackTapped) },
        modifier = Modifier.fillMaxWidth(),
        role = OpenCodeButtonRole.Destructive,
    )
}

@Composable
private fun CodeStep(integration: OpenCodeIntegration, step: Step.Code, send: (Action) -> Unit) {
    val attempt = step.attempt
    var code by remember(attempt.attemptID) { mutableStateOf("") }
    HidesFromScreenshots()
    Body(stringResource(R.string.settings_connections_code_description, integration.name))
    if (attempt.notice.isNotEmpty()) Body(attempt.notice)
    if (attempt.instructions.isNotEmpty()) Body(attempt.instructions)
    OpenCodeTextField(
        value = code,
        onValueChange = { code = it },
        modifier = Modifier.fillMaxWidth(),
        label = stringResource(R.string.settings_connections_code_label),
        singleLine = true,
        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false),
    )
    ErrorLine(step.error)
    BusyButton(stringResource(R.string.settings_connections_continue), step.isSubmitting, code.isNotBlank()) { send(Action.CodeSubmitted(code)) }
    OpenCodeSecondaryButton(stringResource(R.string.settings_connections_open_browser), onClick = { send(Action.OpenBrowserTapped) }, modifier = Modifier.fillMaxWidth())
}

@Composable
private fun CommandStep(step: Step.Command, send: (Action) -> Unit) {
    Waiting(stringResource(R.string.settings_connections_command_waiting))
    if (step.output.isNotBlank()) CodeBox(step.output.trim(), null, send, copies = false)
    OpenCodeSecondaryButton(
        stringResource(R.string.settings_connections_cancel),
        onClick = { send(Action.BackTapped) },
        modifier = Modifier.fillMaxWidth(),
        role = OpenCodeButtonRole.Destructive,
    )
}

// Connected

private const val modelsShownAtFirst = 6

@Composable
private fun ConnectedStep(state: ConnectionsFeature.State, integration: OpenCodeIntegration, step: Step.Connected, send: (Action) -> Unit) {
    StatusLine(SFSymbol.CheckmarkCircleFill, SettingsTint.Green.color(), stringResource(R.string.settings_connections_connected_title, integration.name))
    val models = step.models
    if (models == null) {
        Waiting(stringResource(R.string.settings_connections_loading_models))
    } else if (models.isEmpty()) {
        Body(stringResource(R.string.settings_connections_models_note))
    } else {
        ModelList(models, picks = state.picksModel, send)
    }
    OpenCodePrimaryButton(stringResource(R.string.settings_connections_done), onClick = { send(Action.SheetDismissed) }, modifier = Modifier.fillMaxWidth())
}

@Composable
private fun ModelList(models: List<OpenCodeModel>, picks: Boolean, send: (Action) -> Unit) {
    var showsAll by remember { mutableStateOf(false) }
    val shown = if (showsAll) models else models.take(modelsShownAtFirst)
    Text(
        stringResource(if (picks) R.string.settings_connections_choose_model else R.string.settings_connections_available_models),
        style = OpenCodeTextStyles.footnote,
        color = OpenCodeTheme.colors.secondaryText,
    )
    Card {
        shown.forEachIndexed { index, model ->
            if (index > 0) SettingsDivider()
            SettingsRowFrame(onClick = if (picks) ({ send(Action.ModelPicked(model)) }) else null) {
                SettingsRowText(model.name, null, Modifier.weight(1f))
                if (picks) OpenCodeIcon(SFSymbol.ChevronRight, contentDescription = null, size = 16.dp, tint = OpenCodeTheme.colors.secondaryText)
            }
        }
        if (shown.size < models.size) {
            SettingsDivider()
            SettingsRowFrame(onClick = { showsAll = true }) {
                Text(stringResource(R.string.settings_connections_show_all_models, models.size), style = SettingsText.title, color = OpenCodeTheme.colors.accent)
            }
        }
    }
}