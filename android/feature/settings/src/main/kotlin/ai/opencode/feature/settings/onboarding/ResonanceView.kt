package ai.opencode.feature.settings.onboarding

import ai.opencode.core.R as CoreR
import ai.opencode.core.motion.rememberReduceMotion
import ai.opencode.core.tuning.TuningContext
import ai.opencode.core.tuning.TuningContextEffect
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.openCodeTapTarget
import ai.opencode.core.ui.rememberHighContrast
import ai.opencode.feature.settings.R
import ai.opencode.feature.settings.servers.CameraPermissionHost
import ai.opencode.server.OpenCodeServer
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedContentTransitionScope
import androidx.compose.animation.ContentTransform
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.VisibilityThreshold
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import kotlinx.coroutines.delay
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * The Resonance onboarding's root: the field under every page, the page [screen] says shows, the
 * scanner's camera, the Add Server sheet and the deep link dialog. [onPasteLink] pairs from the
 * clipboard (the scanner's Paste Link).
 */
@Composable
fun ResonanceView(
    screen: ResonanceScreen,
    entry: ResonanceManualEntry,
    onLinkChange: (String) -> Unit,
    onNameChange: (String) -> Unit,
    onUsernameChange: (String) -> Unit,
    onPasswordChange: (String) -> Unit,
    onHeadersChange: (List<OpenCodeServer.Header>) -> Unit,
    send: (ResonanceFeature.Action) -> Unit,
    onDeepLinkCancel: (id: String) -> Unit,
    onDeepLinkPair: (id: String) -> Unit,
    onCopy: (text: String) -> Unit,
    onCopyErrorReport: () -> Unit,
    onPasteLink: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val reduceMotion = rememberReduceMotion()
    val highContrast = rememberHighContrast()
    val dark = OpenCodeTheme.colors.isDark
    val basePalette = remember(dark, highContrast) { ResonancePalette.make(dark, highContrast) }
    val cameraPalette = remember(basePalette, highContrast) { basePalette.overCamera(highContrast) }
    val palette = if (screen.isOverCamera) cameraPalette else basePalette
    val input = remember { ResonanceFieldInput() }
    val currentSend by rememberUpdatedState(send)
    val activity = LocalActivity.current

    TuningContextEffect(TuningContext.resonance)
    DisposableEffect(input) {
        ResonanceTunables.register()
        input.prepare()
        currentSend(ResonanceFeature.Action.Appeared)
        onDispose {
            input.touchEnded()
            if (activity?.isChangingConfigurations != true) currentSend(ResonanceFeature.Action.Disappeared)
        }
    }
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner, input) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) input.touchEnded()
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }
    CameraPermissionHost()

    val touchable = screen.deepLink == null && !screen.isManualOpen
    LaunchedEffect(touchable) {
        if (!touchable) input.touchEnded()
    }

    BackHandler(enabled = screen.page != ResonanceScreen.Page.Onboarding && !screen.isManualOpen && screen.deepLink == null) {
        when (screen.page) {
            ResonanceScreen.Page.Scan -> send(ResonanceFeature.Action.CancelScanTapped)
            is ResonanceScreen.Page.Pairing -> send(ResonanceFeature.Action.CancelPairingTapped)
            ResonanceScreen.Page.Failure -> send(ResonanceFeature.Action.FailureCancelTapped)
            ResonanceScreen.Page.Connected, ResonanceScreen.Page.Onboarding -> Unit
        }
    }

    val canvas = animateColorAsState(palette.canvas, ResonanceTunables.enter.animation(reduceMotion), label = "resonance.canvas")

    BoxWithConstraints(modifier.fillMaxSize().drawBehind { drawRect(canvas.value) }) {
        val density = LocalDensity.current
        val safeTop = WindowInsets.safeDrawing.getTop(density) / density.density
        val navigationBottom = WindowInsets.navigationBars.getBottom(density) / density.density
        val bottomPadding = max(BASE_BOTTOM, navigationBottom + 12f)
        // The same inset on both sides, so the pages stay centred under the mark beside a cutout.
        val layoutDirection = LocalLayoutDirection.current
        val sideInset = with(density) {
            max(
                WindowInsets.safeDrawing.getLeft(this, layoutDirection),
                WindowInsets.safeDrawing.getRight(this, layoutDirection),
            ).toDp()
        }
        val width = maxWidth.value
        val height = maxHeight.value
        val geometry = remember(width, height, safeTop, bottomPadding) {
            ResonanceGeometry(width, height - (bottomPadding - BASE_BOTTOM), safeTop)
        }
        val fontScale = density.fontScale
        val overflowed = remember(width, height, fontScale) { mutableStateOf(false) }
        val flowing = fontScale >= ResonanceLayout.FLOWING_FONT_SCALE || height < ResonanceLayout.FLOWING_HEIGHT || overflowed.value
        val textTop = remember { mutableFloatStateOf(Float.NaN) }
        val onOverflow = remember(overflowed) { { if (!overflowed.value) overflowed.value = true } }
        val onTextTop = remember(textTop, density) {
            { top: Float ->
                val old = textTop.floatValue
                if (old.isNaN() || abs(top - old) * density.density >= 1f) textTop.floatValue = top
            }
        }
        val layout = ResonancePageLayout(geometry, flowing, BASE_BOTTOM.dp + (bottomPadding - BASE_BOTTOM).dp, reduceMotion)

        val measured = textTop.floatValue.takeIf { !it.isNaN() && screen.page == ResonanceScreen.Page.Onboarding && !flowing }
        val scene = ResonanceFieldScene.make(screen, geometry, measured, isAccessibilitySize = flowing, highContrast = highContrast)

        ResonanceStatusBarEffect(lightIcons = !dark && !screen.isOverCamera)
        ResonanceCameraLayer(
            visible = screen.isOverCamera,
            isLocked = screen.isLocked,
            geometry = geometry,
            reduceMotion = reduceMotion,
            onCode = { currentSend(ResonanceFeature.Action.CodeFound(it)) },
        )
        ResonanceFieldView(scene, input, Modifier.fillMaxSize().clearAndSetSemantics {})
        Box(Modifier.fillMaxSize().then(if (touchable) Modifier.resonanceFieldTouches(input) else Modifier))

        val enterOffset = with(density) { 10.dp.roundToPx() }
        val leaveOffset = with(density) { 8.dp.roundToPx() }
        AnimatedContent(
            targetState = screen,
            contentKey = { pageKind(it.page) },
            transitionSpec = { pageTransition(reduceMotion, enterOffset, leaveOffset) },
            modifier = Modifier
                .fillMaxSize()
                .padding(horizontal = sideInset)
                .consumeWindowInsets(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal)),
            label = "resonance.page",
        ) { shown ->
            val shownPalette = if (shown.isOverCamera) cameraPalette else basePalette
            ResonanceColumnWidth {
                when (shown.page) {
                    ResonanceScreen.Page.Onboarding -> ResonanceOnboardingPage(shown, shownPalette, layout, send, onCopy, onOverflow, onTextTop)
                    ResonanceScreen.Page.Scan -> ResonanceScanPage(shown, shownPalette, layout, send, onPasteLink, onOverflow)
                    is ResonanceScreen.Page.Pairing -> ResonancePairingPage(shown, shownPalette, layout, send, onOverflow)
                    ResonanceScreen.Page.Connected -> ResonanceConnectedPage(shown, shownPalette, layout, onOverflow)
                    ResonanceScreen.Page.Failure -> ResonanceFailurePage(shown, shownPalette, layout, send, onCopyErrorReport, onOverflow)
                }
            }
        }

        ResonanceStatusAnnouncement(screen)
        ResonanceManualSheet(
            isOpen = screen.isManualOpen,
            screen = screen,
            palette = basePalette,
            entry = entry,
            reduceMotion = reduceMotion,
            onLinkChange = onLinkChange,
            onNameChange = onNameChange,
            onUsernameChange = onUsernameChange,
            onPasswordChange = onPasswordChange,
            onHeadersChange = onHeadersChange,
            send = send,
        )
        val deepLink = screen.deepLink
        if (deepLink != null) {
            ResonanceDeepLinkDialog(deepLink, onCancel = { onDeepLinkCancel(deepLink.id) }, onPair = { onDeepLinkPair(deepLink.id) })
        }
    }
}

private const val BASE_BOTTOM = 28f
private const val PAIR_COMMAND = "opencode pair --remote"

/** Where pages sit and whether they flow. */
@Immutable
internal data class ResonancePageLayout(
    val geometry: ResonanceGeometry,
    val flowing: Boolean,
    val bottomPadding: Dp,
    val reduceMotion: Boolean,
)

private fun pageKind(page: ResonanceScreen.Page): Int = when (page) {
    ResonanceScreen.Page.Onboarding -> 0
    ResonanceScreen.Page.Scan -> 1
    is ResonanceScreen.Page.Pairing -> 2
    ResonanceScreen.Page.Connected -> 3
    ResonanceScreen.Page.Failure -> 4
}

private fun AnimatedContentTransitionScope<ResonanceScreen>.pageTransition(
    reduceMotion: Boolean,
    enterOffset: Int,
    leaveOffset: Int,
): ContentTransform {
    val fadeInSpec = ResonanceTunables.enter.animation<Float>(reduceMotion, delaySeconds = 0.12)
    val fadeOutSpec = ResonanceTunables.exit.animation<Float>(reduceMotion)
    if (reduceMotion) {
        return (fadeIn(fadeInSpec) togetherWith fadeOut(fadeOutSpec)).using(null)
    }
    val leaving = if (initialState.page == ResonanceScreen.Page.Onboarding) -leaveOffset else enterOffset
    val enter = fadeIn(fadeInSpec) +
        slideInVertically(ResonanceTunables.enter.animation(false, delaySeconds = 0.08, visibilityThreshold = IntOffset.VisibilityThreshold)) { enterOffset }
    val exit = fadeOut(fadeOutSpec) +
        slideOutVertically(ResonanceTunables.exit.animation(false, visibilityThreshold = IntOffset.VisibilityThreshold)) { leaving }
    return (enter togetherWith exit).using(null)
}

/** Says the pairing status out loud as it changes; the pages' own words say it to the eye. */
@Composable
private fun ResonanceStatusAnnouncement(screen: ResonanceScreen) {
    val status = when (screen.page) {
        is ResonanceScreen.Page.Pairing -> stringResource(R.string.settings_resonance_pairing)
        ResonanceScreen.Page.Failure -> screen.failureTitle ?: stringResource(R.string.settings_resonance_failure_title)
        else -> null
    }
    Box(
        Modifier.size(1.dp).semantics {
            liveRegion = LiveRegionMode.Polite
            if (status != null) contentDescription = status
        },
    )
}

/** Pair with your computer: Desktop or CLI steps, Scan Code and Add Server Manually. */
@Composable
private fun ResonanceOnboardingPage(
    screen: ResonanceScreen,
    palette: ResonancePalette,
    layout: ResonancePageLayout,
    send: (ResonanceFeature.Action) -> Unit,
    onCopy: (String) -> Unit,
    onOverflow: () -> Unit,
    onTextTop: (Float) -> Unit,
) {
    val actions: @Composable () -> Unit = {
        ResonanceActions {
            ResonancePrimaryButton(
                stringResource(R.string.settings_resonance_scan_code),
                palette,
                onClick = { send(ResonanceFeature.Action.ScanTapped) },
                symbol = SFSymbol.QrcodeViewfinder,
            )
            ResonanceQuietButton(stringResource(R.string.settings_resonance_add_manually), palette, onClick = { send(ResonanceFeature.Action.AddManuallyTapped) })
        }
    }
    if (!layout.flowing) {
        ResonancePinnedPage(
            geometry = layout.geometry,
            bottomPadding = layout.bottomPadding,
            bodyTop = null,
            onOverflow = onOverflow,
            onBodyTop = onTextTop,
            bodyGap = 23.dp,
            actions = actions,
        ) {
            Column(Modifier.fillMaxWidth().padding(horizontal = 24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                ResonanceOnboardingWords(screen.mode, palette, layout, send, onCopy)
            }
        }
    } else {
        ResonanceFlowPage(
            geometry = layout.geometry,
            bottomPadding = layout.bottomPadding,
            reservesMark = true,
            actions = {
                ResonancePrimaryButton(
                    stringResource(R.string.settings_resonance_scan_code),
                    palette,
                    onClick = { send(ResonanceFeature.Action.ScanTapped) },
                    symbol = SFSymbol.QrcodeViewfinder,
                )
                ResonanceQuietButton(stringResource(R.string.settings_resonance_add_manually), palette, onClick = { send(ResonanceFeature.Action.AddManuallyTapped) })
            },
        ) {
            Column(Modifier.fillMaxWidth().padding(horizontal = 24.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                ResonanceOnboardingWords(screen.mode, palette, layout, send, onCopy)
            }
        }
    }
}

@Composable
private fun ResonanceOnboardingWords(
    mode: ResonanceFeature.Mode,
    palette: ResonancePalette,
    layout: ResonancePageLayout,
    send: (ResonanceFeature.Action) -> Unit,
    onCopy: (String) -> Unit,
) {
    Text(
        stringResource(R.string.settings_resonance_title),
        style = ResonanceText.title,
        color = palette.fg,
        textAlign = TextAlign.Center,
        modifier = Modifier.semantics { heading() },
    )
    Spacer(Modifier.height(7.dp))
    ResonanceModePicker(mode, palette, layout.reduceMotion, onSelect = { send(ResonanceFeature.Action.ModeTapped(it)) })
    Spacer(Modifier.height(15.dp))
    ResonanceSteps(mode, palette, layout, onCopy)
}

/** Desktop or CLI: a two-segment control whose thumb slides. */
@Composable
private fun ResonanceModePicker(
    mode: ResonanceFeature.Mode,
    palette: ResonancePalette,
    reduceMotion: Boolean,
    onSelect: (ResonanceFeature.Mode) -> Unit,
) {
    val target = if (mode == ResonanceFeature.Mode.cli) 1f else 0f
    val position = remember { Animatable(target) }
    LaunchedEffect(target, reduceMotion) {
        if (reduceMotion) position.snapTo(target) else position.animateTo(target, ResonanceTunables.thumb.spec())
    }
    val label = stringResource(R.string.settings_resonance_mode_label)
    val edge = if (palette.canvas.luminanceIsDark()) Color.White.copy(alpha = 0.1f) else Color.Black.copy(alpha = 0.08f)
    val options = listOf(
        ResonanceFeature.Mode.desktop to stringResource(R.string.settings_resonance_mode_desktop),
        ResonanceFeature.Mode.cli to stringResource(R.string.settings_resonance_mode_cli),
    )
    Layout(
        modifier = Modifier.semantics { contentDescription = label }.selectableGroup(),
        content = {
            Box(Modifier.background(palette.track, OpenCodeShape.control))
            Box(Modifier.background(palette.thumb, OpenCodeShape.control).border(1.dp, edge, OpenCodeShape.control))
            for ((option, text) in options) {
                val selected = option == mode
                Box(
                    Modifier
                        .selectable(
                            selected = selected,
                            onClick = { if (!selected) onSelect(option) },
                            role = Role.RadioButton,
                            interactionSource = remember { MutableInteractionSource() },
                            indication = null,
                        ),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text,
                        style = ResonanceText.segment,
                        fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                        color = if (selected) palette.fg else palette.fg2,
                        textAlign = TextAlign.Center,
                        modifier = Modifier.padding(horizontal = 14.dp),
                    )
                }
            }
        },
    ) { measurables, constraints ->
        val inset = 2.dp.roundToPx()
        val maxHalf = ((constraints.maxWidth - 2 * inset) / 2).coerceAtLeast(0)
        var textWidth = 0
        for (i in 2..3) textWidth = max(textWidth, measurables[i].maxIntrinsicWidth(Constraints.Infinity))
        val half = max(84.dp.roundToPx(), textWidth + 4.dp.roundToPx()).coerceAtMost(maxHalf)
        var textHeight = 0
        for (i in 2..3) textHeight = max(textHeight, measurables[i].minIntrinsicHeight(half))
        val thumbHeight = max(28.dp.roundToPx(), textHeight + 8.dp.roundToPx())
        val trackWidth = 2 * half + 2 * inset
        val trackHeight = thumbHeight + 2 * inset
        val height = max(48.dp.roundToPx(), trackHeight)
        val track = measurables[0].measure(Constraints.fixed(trackWidth, trackHeight))
        val thumb = measurables[1].measure(Constraints.fixed(half, thumbHeight))
        val first = measurables[2].measure(Constraints.fixed(half, height))
        val second = measurables[3].measure(Constraints.fixed(half, height))
        layout(trackWidth, height) {
            val trackY = (height - trackHeight) / 2
            track.place(0, trackY)
            thumb.place(inset + (position.value * half).roundToInt(), trackY + inset)
            first.place(inset, 0)
            second.place(inset + half, 0)
        }
    }
}

private fun Color.luminanceIsDark(): Boolean = (red * 0.2126f + green * 0.7152f + blue * 0.0722f) < 0.5f

/** Both lists stay laid out, so the block keeps the taller one's height while they cross. */
@Composable
private fun ResonanceSteps(
    mode: ResonanceFeature.Mode,
    palette: ResonancePalette,
    layout: ResonancePageLayout,
    onCopy: (String) -> Unit,
) {
    val target = if (mode == ResonanceFeature.Mode.cli) 1f else 0f
    val progress = remember { Animatable(target) }
    val reduceMotion = layout.reduceMotion
    LaunchedEffect(target, reduceMotion) {
        progress.animateTo(target, ResonanceTunables.steps.animation(reduceMotion))
    }
    val travel = with(LocalDensity.current) { 18.dp.toPx() }
    val desktopShown = mode == ResonanceFeature.Mode.desktop
    Box(
        Modifier.then(if (layout.flowing) Modifier.fillMaxWidth() else Modifier).heightIn(min = 100.dp),
        contentAlignment = if (layout.flowing) Alignment.TopStart else Alignment.Center,
    ) {
        Column(
            Modifier
                .graphicsLayer {
                    alpha = 1f - progress.value
                    translationX = if (reduceMotion) 0f else -travel * progress.value
                }
                .then(if (desktopShown) Modifier else Modifier.clearAndSetSemantics {}),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            ResonanceStep(1, stringResource(R.string.settings_resonance_desktop_step_open), palette)
            ResonanceStep(2, stringResource(R.string.settings_resonance_desktop_step_settings), palette)
            ResonanceStep(3, stringResource(R.string.settings_resonance_desktop_step_pair), palette)
        }
        Column(
            Modifier
                .graphicsLayer {
                    alpha = progress.value
                    translationX = if (reduceMotion) 0f else travel * (1f - progress.value)
                }
                .then(if (!desktopShown) Modifier else Modifier.clearAndSetSemantics {}),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            ResonanceStep(1, stringResource(R.string.settings_resonance_cli_step_run), palette) {
                ResonanceCommandButton(
                    command = PAIR_COMMAND,
                    palette = palette,
                    enabled = !desktopShown,
                    reduceMotion = reduceMotion,
                    onCopy = onCopy,
                    modifier = Modifier.padding(top = 5.dp),
                )
            }
            ResonanceStep(2, stringResource(R.string.settings_resonance_cli_step_scan), palette)
        }
    }
}

@Composable
private fun ResonanceStep(number: Int, text: String, palette: ResonancePalette, extra: @Composable () -> Unit = {}) {
    val rich = remember(text, palette) {
        resonanceRichText(text, SpanStyle(fontWeight = FontWeight.SemiBold, color = palette.fg), codeSpan(palette.fg))
    }
    val spoken = stringResource(R.string.settings_resonance_step, number, rich.text)
    Row {
        Text(
            number.toString(),
            style = ResonanceText.stepNumber,
            color = palette.fg3,
            modifier = Modifier.widthIn(min = 25.dp).clearAndSetSemantics {},
        )
        Column {
            Text(rich, style = ResonanceText.body, color = palette.fg2, modifier = Modifier.semantics { contentDescription = spoken })
            extra()
        }
    }
}

/** The terminal command in a well; tapping copies it, and a check shows for a moment. */
@Composable
private fun ResonanceCommandButton(
    command: String,
    palette: ResonancePalette,
    enabled: Boolean,
    reduceMotion: Boolean,
    onCopy: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    var copies by remember { mutableIntStateOf(0) }
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copies) {
        if (copies == 0) return@LaunchedEffect
        copied = true
        delay((ResonanceTunables.copiedHold.value * 1000).toLong())
        copied = false
    }
    val check = animateFloatAsState(if (copied) 1f else 0f, ResonanceTunables.thumb.animation(reduceMotion), label = "resonance.copied")
    val label = stringResource(R.string.settings_resonance_copy_command, command)
    val copiedText = stringResource(CoreR.string.common_copied)
    Box(
        modifier
            .clip(OpenCodeShape.control)
            .clickable(enabled = enabled, role = Role.Button) {
                onCopy(command)
                copies += 1
            }
            .openCodeTapTarget()
            .clearAndSetSemantics {
                contentDescription = label
                if (copied) stateDescription = copiedText
            },
    ) {
        Row(
            Modifier
                .heightIn(min = 36.dp)
                .background(palette.well, OpenCodeShape.control)
                .border(1.dp, palette.hair, OpenCodeShape.control)
                .padding(start = 12.dp, end = 10.dp, top = 8.dp, bottom = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text("$", style = ResonanceText.command, color = palette.fg3)
            Text(command, style = ResonanceText.command, color = palette.fg, modifier = Modifier.weight(1f, fill = false))
            Box(contentAlignment = Alignment.Center) {
                OpenCodeIcon(
                    SFSymbol.DocOnDoc,
                    contentDescription = null,
                    size = 15.dp,
                    tint = palette.fg3,
                    modifier = Modifier.graphicsLayer {
                        alpha = 1f - check.value
                        val s = 1f - 0.5f * check.value
                        scaleX = s
                        scaleY = s
                    },
                )
                OpenCodeIcon(
                    SFSymbol.Checkmark,
                    contentDescription = null,
                    size = 15.dp,
                    tint = palette.fg,
                    modifier = Modifier.graphicsLayer {
                        alpha = check.value
                        val s = 0.5f + 0.5f * check.value
                        scaleX = s
                        scaleY = s
                    },
                )
            }
        }
    }
}
