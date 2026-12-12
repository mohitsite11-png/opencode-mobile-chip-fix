package ai.opencode.feature.settings.onboarding

import ai.opencode.core.R as CoreR
import ai.opencode.core.diagnostics.HidesFromScreenshots
import ai.opencode.core.motion.Motion
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeIconButton
import ai.opencode.core.ui.OpenCodeIconButtonStyle
import ai.opencode.core.ui.SFSymbol
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.runtime.key
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import ai.opencode.core.ui.OpenCodeAlertDialog
import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeSheetHandle
import ai.opencode.core.ui.openCodeTapTarget
import ai.opencode.feature.settings.R
import ai.opencode.server.OpenCodeServer
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.plus
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties

/** Add Server: a pairing link, or a server's address and how to sign in, with an optional name, then Connect. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ResonanceManualSheet(
    isOpen: Boolean,
    screen: ResonanceScreen,
    palette: ResonancePalette,
    entry: ResonanceManualEntry,
    reduceMotion: Boolean,
    onLinkChange: (String) -> Unit,
    onNameChange: (String) -> Unit,
    onUsernameChange: (String) -> Unit,
    onPasswordChange: (String) -> Unit,
    onHeadersChange: (List<OpenCodeServer.Header>) -> Unit,
    send: (ResonanceFeature.Action) -> Unit,
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    var shown by remember { mutableStateOf(isOpen) }
    LaunchedEffect(isOpen) {
        if (isOpen) {
            shown = true
        } else if (shown) {
            sheetState.hide()
            shown = false
        }
    }
    if (!shown) return
    // Leaving, the sheet keeps what it showed.
    val current = ResonanceManualContent(screen, entry)
    var last by remember { mutableStateOf(current) }
    SideEffect { if (isOpen) last = current }
    val content = if (isOpen) current else last

    ModalBottomSheet(
        onDismissRequest = {
            shown = false
            if (isOpen) send(ResonanceFeature.Action.ManualCancelTapped)
        },
        modifier = Modifier.statusBarsPadding(),
        sheetState = sheetState,
        shape = OpenCodeShape.sheetTop,
        containerColor = palette.sheet,
        contentColor = palette.fg,
        tonalElevation = 0.dp,
        scrimColor = palette.scrim,
        dragHandle = { OpenCodeSheetHandle() },
        contentWindowInsets = { WindowInsets.safeDrawing.only(WindowInsetsSides.Bottom) },
    ) {
        ResonanceManualForm(
            content,
            palette,
            reduceMotion,
            onLinkChange,
            onNameChange,
            onUsernameChange,
            onPasswordChange,
            onHeadersChange,
            send,
        )
    }
}

private data class ResonanceManualContent(val screen: ResonanceScreen, val entry: ResonanceManualEntry)

@Composable
private fun ResonanceManualForm(
    content: ResonanceManualContent,
    palette: ResonancePalette,
    reduceMotion: Boolean,
    onLinkChange: (String) -> Unit,
    onNameChange: (String) -> Unit,
    onUsernameChange: (String) -> Unit,
    onPasswordChange: (String) -> Unit,
    onHeadersChange: (List<OpenCodeServer.Header>) -> Unit,
    send: (ResonanceFeature.Action) -> Unit,
) {
    val screen = content.screen
    val entry = content.entry
    val usesAddress = screen.manualMethod == ResonanceFeature.ManualMethod.address
    val keyboard = LocalSoftwareKeyboardController.current
    val connect = {
        if (screen.isConnectEnabled) {
            keyboard?.hide()
            send(ResonanceFeature.Action.ConnectTapped)
        }
    }
    // The keyboard leaves with the sheet, not after it.
    LaunchedEffect(screen.isManualOpen) {
        if (!screen.isManualOpen) keyboard?.hide()
    }
    Column(
        Modifier
            .fillMaxWidth()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 20.dp)
            .padding(bottom = 12.dp),
    ) {
        ResonanceNavBar(
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
            leading = {
                TextButton(onClick = { send(ResonanceFeature.Action.ManualCancelTapped) }, shape = OpenCodeShape.control) {
                    Text(stringResource(CoreR.string.common_cancel), style = ResonanceText.sheetButton, color = palette.fg)
                }
            },
            title = {
                Text(
                    stringResource(R.string.settings_resonance_add_server),
                    style = ResonanceText.navTitle,
                    color = palette.fg,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.semantics { heading() },
                )
            },
        )

        // Its password and headers, out of problem reports and voice screenshots.
        HidesFromScreenshots(usesAddress)
        // Typing carries over: the keyboard stays up on the other method's first field.
        val focus = LocalFocusManager.current
        val linkFocus = remember { FocusRequester() }
        val addressFocus = remember { FocusRequester() }
        var fieldsHaveFocus by remember { mutableStateOf(false) }
        LaunchedEffect(usesAddress) {
            if (!fieldsHaveFocus) return@LaunchedEffect
            withFrameNanos {}
            val moved = (if (usesAddress) addressFocus else linkFocus).requestFocus()
            if (!moved) focus.clearFocus()
        }
        // The sheet grows and shrinks with its fields; they swap on the next frame.
        ResonanceMethodFields(
            usesAddress = usesAddress,
            modifier = Modifier
                .onFocusChanged { fieldsHaveFocus = it.hasFocus }
                .animateContentSize(Motion.layout.animation(reduceMotion = reduceMotion)),
            link = { ResonanceLinkFields(content, palette, linkFocus, onLinkChange, connect, send) },
            address = {
                ResonanceAddressFields(content, palette, addressFocus, onLinkChange, onUsernameChange, onPasswordChange, connect)
            },
        )

        ResonanceGroupHead(stringResource(R.string.settings_resonance_name_header), palette, Modifier.padding(top = 24.dp))
        val nameLabel = stringResource(R.string.settings_resonance_name_label)
        ResonanceFieldRow(palette, Modifier.padding(top = 8.dp)) {
            ResonanceTextField(
                value = entry.name,
                onValueChange = onNameChange,
                placeholder = screen.namePrompt,
                style = ResonanceText.field,
                palette = palette,
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Words, imeAction = ImeAction.Done),
                keyboardActions = KeyboardActions(onDone = { connect() }),
                accessibilityLabel = nameLabel,
                modifier = Modifier.weight(1f),
            )
        }

        AnimatedVisibility(
            visible = usesAddress,
            enter = expandVertically(Motion.layout.animation(reduceMotion = reduceMotion), Alignment.Top) +
                fadeIn(Motion.layout.animation(reduceMotion = reduceMotion)),
            exit = shrinkVertically(Motion.layout.animation(reduceMotion = reduceMotion), Alignment.Top) +
                fadeOut(Motion.layout.animation(reduceMotion = reduceMotion)),
        ) {
            ResonanceHeaderFields(entry, palette, reduceMotion, onHeadersChange)
        }

        ResonancePrimaryButton(
            screen.manualProgress ?: stringResource(R.string.settings_resonance_connect),
            palette,
            onClick = connect,
            enabled = screen.isConnectEnabled,
            modifier = Modifier.padding(top = 28.dp).padding(horizontal = 4.dp),
        )
        ResonanceMethodSwitch(usesAddress, screen.manualProgress == null, palette, send)
    }
}

/** Both methods' fields stay composed, so switching places the other set without building it. */
@Composable
private fun ResonanceMethodFields(
    usesAddress: Boolean,
    modifier: Modifier,
    link: @Composable () -> Unit,
    address: @Composable () -> Unit,
) {
    Layout(
        contents = listOf({ Column { link() } }, { Column { address() } }),
        modifier = modifier,
    ) { (linkFields, addressFields), constraints ->
        val linkPlaceable = linkFields.first().measure(constraints)
        val addressPlaceable = addressFields.first().measure(constraints)
        val shown = if (usesAddress) addressPlaceable else linkPlaceable
        layout(shown.width, shown.height) { shown.place(0, 0) }
    }
}

/**
 * The quiet way to the other method, as the desktop's connect dialog has it: a pairing link is
 * the way in, a server's address the fallback.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ResonanceMethodSwitch(
    usesAddress: Boolean,
    enabled: Boolean,
    palette: ResonancePalette,
    send: (ResonanceFeature.Action) -> Unit,
) {
    val other = if (usesAddress) ResonanceFeature.ManualMethod.link else ResonanceFeature.ManualMethod.address
    FlowRow(
        modifier = Modifier.fillMaxWidth().padding(top = 4.dp),
        horizontalArrangement = Arrangement.Center,
        itemVerticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            stringResource(if (usesAddress) R.string.settings_resonance_have_link_prompt else R.string.settings_resonance_no_link_prompt),
            style = ResonanceText.groupHint,
            color = palette.fg3,
        )
        TextButton(
            onClick = { send(ResonanceFeature.Action.ManualMethodTapped(other)) },
            enabled = enabled,
            shape = OpenCodeShape.control,
            modifier = Modifier.heightIn(min = 48.dp),
        ) {
            Text(
                stringResource(if (usesAddress) R.string.settings_resonance_use_link else R.string.settings_resonance_enter_address),
                style = ResonanceText.groupHint,
                fontWeight = FontWeight.SemiBold,
                color = palette.fg,
            )
        }
    }
}

/** The link, with Paste, and where to copy it from. */
@Composable
private fun ResonanceLinkFields(
    content: ResonanceManualContent,
    palette: ResonancePalette,
    focus: FocusRequester,
    onLinkChange: (String) -> Unit,
    connect: () -> Unit,
    send: (ResonanceFeature.Action) -> Unit,
) {
    val screen = content.screen
    val linkLabel = stringResource(R.string.settings_resonance_link_header)
    ResonanceGroupHead(linkLabel, palette, Modifier.padding(top = 8.dp))
    ResonanceFieldRow(palette, Modifier.padding(top = 8.dp)) {
        ResonanceTextField(
            value = content.entry.link,
            onValueChange = onLinkChange,
            placeholder = stringResource(R.string.settings_resonance_link_placeholder),
            style = ResonanceText.fieldMono,
            palette = palette,
            keyboardOptions = KeyboardOptions(
                capitalization = KeyboardCapitalization.None,
                autoCorrectEnabled = false,
                keyboardType = KeyboardType.Uri,
                imeAction = ImeAction.Go,
            ),
            keyboardActions = KeyboardActions(onGo = { connect() }),
            accessibilityLabel = linkLabel,
            modifier = Modifier.weight(1f).focusRequester(focus),
        )
        ResonancePasteButton(screen.linkPasted, palette, onClick = { send(ResonanceFeature.Action.ManualPasteTapped) })
    }
    ResonanceManualHint(screen.manualProblem, stringResource(R.string.settings_resonance_link_hint), palette)
}

/** The server's address, and the username and password it asks for. */
@Composable
private fun ResonanceAddressFields(
    content: ResonanceManualContent,
    palette: ResonancePalette,
    focus: FocusRequester,
    onAddressChange: (String) -> Unit,
    onUsernameChange: (String) -> Unit,
    onPasswordChange: (String) -> Unit,
    connect: () -> Unit,
) {
    val addressLabel = stringResource(R.string.settings_resonance_address_header)
    ResonanceGroupHead(addressLabel, palette, Modifier.padding(top = 8.dp))
    ResonanceFieldRow(palette, Modifier.padding(top = 8.dp)) {
        ResonanceTextField(
            value = content.entry.link,
            onValueChange = onAddressChange,
            placeholder = ADDRESS_PLACEHOLDER,
            style = ResonanceText.fieldMono,
            palette = palette,
            keyboardOptions = KeyboardOptions(
                capitalization = KeyboardCapitalization.None,
                autoCorrectEnabled = false,
                keyboardType = KeyboardType.Uri,
                imeAction = ImeAction.Next,
            ),
            keyboardActions = KeyboardActions.Default,
            accessibilityLabel = addressLabel,
            modifier = Modifier.weight(1f).focusRequester(focus),
        )
    }
    val usernameLabel = stringResource(R.string.settings_resonance_username_header)
    ResonanceGroupHead(usernameLabel, palette, Modifier.padding(top = 16.dp))
    ResonanceFieldRow(palette, Modifier.padding(top = 8.dp)) {
        ResonanceTextField(
            value = content.entry.username,
            onValueChange = onUsernameChange,
            placeholder = USERNAME_PLACEHOLDER,
            style = ResonanceText.field,
            palette = palette,
            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, imeAction = ImeAction.Next),
            keyboardActions = KeyboardActions.Default,
            accessibilityLabel = usernameLabel,
            modifier = Modifier.weight(1f),
        )
    }
    val passwordLabel = stringResource(R.string.settings_resonance_password_header)
    ResonanceGroupHead(passwordLabel, palette, Modifier.padding(top = 16.dp))
    var revealsPassword by rememberSaveable { mutableStateOf(false) }
    var isPasswordFocused by remember { mutableStateOf(false) }
    var refocusesPassword by remember { mutableStateOf(false) }
    val passwordFocus = remember { FocusRequester() }
    val eyeFocus = remember { FocusRequester() }
    ResonanceFieldRow(palette, Modifier.padding(top = 8.dp)) {
        // A new field each time the password is shown or hidden: Compose keeps a field's first
        // password flag, so TalkBack would read a shown password as hidden.
        key(revealsPassword) {
            ResonanceTextField(
                value = content.entry.password,
                onValueChange = onPasswordChange,
                placeholder = passwordLabel,
                style = ResonanceText.field,
                palette = palette,
                keyboardOptions = KeyboardOptions(
                    keyboardType = if (revealsPassword) KeyboardType.Text else KeyboardType.Password,
                    autoCorrectEnabled = false,
                    imeAction = ImeAction.Go,
                ),
                keyboardActions = KeyboardActions(onGo = { connect() }),
                accessibilityLabel = passwordLabel,
                visualTransformation = if (revealsPassword) VisualTransformation.None else PasswordVisualTransformation(),
                modifier = Modifier
                    .weight(1f)
                    .focusRequester(passwordFocus)
                    .onFocusChanged { isPasswordFocused = it.isFocused },
            )
        }
        OpenCodeIconButton(
            symbol = if (revealsPassword) SFSymbol.EyeSlash else SFSymbol.Eye,
            contentDescription = stringResource(
                if (revealsPassword) R.string.settings_resonance_hide_password else R.string.settings_resonance_show_password,
            ),
            onClick = {
                refocusesPassword = isPasswordFocused
                // Through the eye, so focus doesn't fall out of the sheet while the field swaps.
                if (isPasswordFocused) eyeFocus.requestFocus()
                revealsPassword = !revealsPassword
            },
            style = OpenCodeIconButtonStyle.Standard,
            tint = palette.fg2,
            modifier = Modifier.focusRequester(eyeFocus),
        )
    }
    LaunchedEffect(revealsPassword) {
        if (!refocusesPassword) return@LaunchedEffect
        refocusesPassword = false
        passwordFocus.requestFocus()
    }
    ResonanceManualHint(content.screen.manualProblem, stringResource(R.string.settings_resonance_password_hint), palette)
}

/** A field group's hint, or what's wrong in its place. */
@Composable
private fun ResonanceManualHint(problem: String?, hint: String, palette: ResonancePalette, top: Dp = 9.dp) {
    val text = if (problem != null) {
        resonanceRichText(problem, SpanStyle(), codeSpan(palette.problem))
    } else {
        remember(hint, palette) {
            resonanceRichText(hint, SpanStyle(fontWeight = FontWeight.Medium, color = palette.fg2), codeSpan(palette.fg2))
        }
    }
    Text(
        text,
        style = ResonanceText.groupHint,
        color = if (problem != null) palette.problem else palette.fg3,
        modifier = Modifier.padding(top = top).padding(horizontal = 14.dp),
    )
}

/** Custom headers: rows of name and value, sent with every request. */
@Composable
private fun ResonanceHeaderFields(
    entry: ResonanceManualEntry,
    palette: ResonancePalette,
    reduceMotion: Boolean,
    onHeadersChange: (List<OpenCodeServer.Header>) -> Unit,
) {
    val headers by rememberUpdatedState(entry.headers)
    val stacks = LocalDensity.current.fontScale > 1.5f
    fun update(index: Int, transform: (OpenCodeServer.Header) -> OpenCodeServer.Header) {
        if (index !in headers.indices) return
        onHeadersChange(headers.toMutableList().also { it[index] = transform(it[index]) })
    }
    Column(Modifier.fillMaxWidth().animateContentSize(Motion.layout.animation(reduceMotion = reduceMotion))) {
        if (headers.isNotEmpty()) {
            ResonanceGroupHead(stringResource(R.string.settings_resonance_headers_header), palette, Modifier.padding(top = 16.dp))
        }
        headers.forEachIndexed { index, header ->
            val nameField: @Composable (Modifier) -> Unit = { modifier ->
                ResonanceTextField(
                    value = header.name,
                    onValueChange = { value -> update(index) { it.copy(name = value) } },
                    placeholder = stringResource(R.string.settings_resonance_header_name),
                    style = ResonanceText.fieldMono,
                    palette = palette,
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, imeAction = ImeAction.Next),
                    keyboardActions = KeyboardActions.Default,
                    accessibilityLabel = stringResource(R.string.settings_resonance_header_name_description, index + 1),
                    modifier = modifier,
                )
            }
            val valueField: @Composable (Modifier) -> Unit = { modifier ->
                ResonanceTextField(
                    value = header.value,
                    onValueChange = { value -> update(index) { it.copy(value = value) } },
                    placeholder = stringResource(R.string.settings_resonance_header_value),
                    style = ResonanceText.fieldMono,
                    palette = palette,
                    keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, imeAction = ImeAction.Next),
                    keyboardActions = KeyboardActions.Default,
                    accessibilityLabel = stringResource(R.string.settings_resonance_header_value_description, index + 1),
                    modifier = modifier,
                )
            }
            val removeButton: @Composable () -> Unit = {
                OpenCodeIconButton(
                    symbol = SFSymbol.MinusCircleFill,
                    contentDescription = stringResource(R.string.settings_resonance_header_remove_description, index + 1),
                    onClick = { if (index in headers.indices) onHeadersChange(headers.filterIndexed { i, _ -> i != index }) },
                    style = OpenCodeIconButtonStyle.Standard,
                    tint = palette.fg3,
                )
            }
            if (stacks) {
                ResonanceFieldRow(palette, Modifier.padding(top = 8.dp)) {
                    nameField(Modifier.weight(1f))
                    removeButton()
                }
                ResonanceFieldRow(palette, Modifier.padding(top = 8.dp)) { valueField(Modifier.weight(1f)) }
            } else {
                ResonanceFieldRow(palette, Modifier.padding(top = 8.dp)) {
                    nameField(Modifier.weight(1f))
                    Box(Modifier.padding(end = 12.dp).width(1.dp).height(24.dp).background(palette.sep))
                    valueField(Modifier.weight(1f))
                    removeButton()
                }
            }
        }
        TextButton(
            onClick = { onHeadersChange(headers + OpenCodeServer.Header("", "")) },
            shape = OpenCodeShape.control,
            modifier = Modifier.padding(top = 4.dp, start = 4.dp).heightIn(min = 48.dp),
        ) {
            OpenCodeIcon(SFSymbol.Plus, contentDescription = null, tint = palette.fg2, modifier = Modifier.size(14.dp))
            Spacer(Modifier.width(6.dp))
            Text(stringResource(R.string.settings_resonance_header_add), style = ResonanceText.groupHint, fontWeight = FontWeight.SemiBold, color = palette.fg2)
        }
        if (headers.isNotEmpty()) {
            ResonanceManualHint(entry.headerProblem, stringResource(R.string.settings_resonance_headers_detail), palette, top = 0.dp)
        }
    }
}

private const val ADDRESS_PLACEHOLDER = "http://192.168.1.20:4096"
private const val USERNAME_PLACEHOLDER = "opencode"

@Composable
private fun ResonanceGroupHead(text: String, palette: ResonancePalette, modifier: Modifier = Modifier) {
    Text(
        text,
        style = ResonanceText.groupHead,
        color = palette.fg3,
        modifier = modifier.padding(horizontal = 16.dp).heightIn(min = 22.dp).semantics { heading() },
    )
}

@Composable
private fun ResonanceFieldRow(palette: ResonancePalette, modifier: Modifier = Modifier, content: @Composable androidx.compose.foundation.layout.RowScope.() -> Unit) {
    Row(
        modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .clip(OpenCodeShape.card)
            .background(palette.group)
            .border(1.dp, palette.sep, OpenCodeShape.card)
            .padding(start = 14.dp, end = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        content = content,
    )
}

@Composable
private fun ResonanceTextField(
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    style: TextStyle,
    palette: ResonancePalette,
    keyboardOptions: KeyboardOptions,
    keyboardActions: KeyboardActions,
    accessibilityLabel: String,
    modifier: Modifier = Modifier,
    visualTransformation: VisualTransformation = VisualTransformation.None,
) {
    BasicTextField(
        value = value,
        onValueChange = onValueChange,
        textStyle = style.copy(color = palette.fg),
        cursorBrush = SolidColor(palette.fg),
        keyboardOptions = keyboardOptions,
        keyboardActions = keyboardActions,
        singleLine = true,
        visualTransformation = visualTransformation,
        modifier = modifier
            .heightIn(min = 48.dp)
            .semantics { contentDescription = accessibilityLabel },
        decorationBox = { inner ->
            Box(Modifier.fillMaxWidth().padding(vertical = 12.dp), contentAlignment = Alignment.CenterStart) {
                if (value.isEmpty()) Text(placeholder, style = style, color = palette.fg3, maxLines = 1)
                inner()
            }
        },
    )
}

/** Paste, reading Pasted for a moment; the button keeps the wider label's width. */
@Composable
private fun ResonancePasteButton(pasted: Boolean, palette: ResonancePalette, onClick: () -> Unit) {
    val paste = stringResource(R.string.settings_resonance_paste)
    val done = stringResource(R.string.settings_resonance_pasted)
    Box(
        Modifier
            .clip(OpenCodeShape.control)
            .clickable(role = Role.Button, onClick = onClick)
            .openCodeTapTarget()
            .semantics { contentDescription = if (pasted) done else paste },
        contentAlignment = Alignment.Center,
    ) {
        Box(
            Modifier
                .heightIn(min = 30.dp)
                .background(palette.track, OpenCodeShape.control)
                .padding(horizontal = 12.dp, vertical = 6.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(paste, style = ResonanceText.pasteButton, color = palette.fg, modifier = Modifier.graphicsLayer { alpha = if (pasted) 0f else 1f })
            Text(done, style = ResonanceText.pasteButton, color = palette.fg, modifier = Modifier.graphicsLayer { alpha = if (pasted) 1f else 0f })
        }
    }
}

/** Pair with the server a link opened the app for, or not. Tapping outside doesn't dismiss it. */
@Composable
internal fun ResonanceDeepLinkDialog(deepLink: ResonanceScreen.DeepLink, onCancel: () -> Unit, onPair: () -> Unit) {
    OpenCodeAlertDialog(
        onDismissRequest = onCancel,
        title = { Text(deepLink.title) },
        text = { Text(deepLink.message) },
        confirmButton = { TextButton(onClick = onPair) { Text(stringResource(R.string.settings_resonance_pair)) } },
        dismissButton = { TextButton(onClick = onCancel) { Text(stringResource(CoreR.string.common_cancel)) } },
        properties = DialogProperties(dismissOnClickOutside = false),
    )
}
