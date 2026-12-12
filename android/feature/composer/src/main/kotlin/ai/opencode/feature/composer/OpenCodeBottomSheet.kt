package ai.opencode.feature.composer

import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.OpenCodeSheetHandle
import ai.opencode.feature.media.TranscriptMetrics
import android.view.KeyEvent
import android.view.Window
import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.BottomSheet
import androidx.compose.material3.BottomSheetDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Scrim
import androidx.compose.material3.SheetState
import androidx.compose.material3.SheetValue
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.currentCompositionLocalContext
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.isTraversalGroup
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.util.WeakHashMap

private class SheetPresentation(val content: @Composable () -> Unit)
private val LocalSheetPresentations = staticCompositionLocalOf<MutableList<SheetPresentation>?> { null }

private class SheetPane {
    var host by mutableStateOf<Rect?>(null)
    var pane by mutableStateOf<Rect?>(null)
    var columnWidth by mutableStateOf<Dp?>(null)
}
private val LocalSheetPane = staticCompositionLocalOf<SheetPane?> { null }

/**
 * The pane in-window sheets centre on, such as the session beside a sidebar. On a pane wider than
 * the readable column they take the composer's width: the column less [composerMargin] each side.
 */
@Composable
fun OpenCodeSheetPane(composerMargin: Dp, modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    val sheetPane = LocalSheetPane.current
    val density = LocalDensity.current
    val tracking = if (sheetPane == null) {
        Modifier
    } else {
        Modifier.onGloballyPositioned {
            val pane = it.boundsInRoot()
            sheetPane.pane = pane
            val readable = TranscriptMetrics.readableColumnWidth
            sheetPane.columnWidth = if (with(density) { pane.width.toDp() } > readable) readable - composerMargin * 2 else null
        }
    }
    Box(modifier.then(tracking)) { content() }
}

/** One full-window overlay above Home's drawer, Catch Up chrome and floating call surfaces. */
@Composable
fun OpenCodeSheetHost(content: @Composable () -> Unit) {
    val presentations = remember { mutableStateListOf<SheetPresentation>() }
    val sheetPane = remember { SheetPane() }
    val covered = presentations.isNotEmpty()
    val focus = remember { FocusRequester() }
    val focusManager = LocalFocusManager.current
    DisposableEffect(covered) {
        val saved = covered && focus.saveFocusedChild()
        if (covered) focusManager.clearFocus()
        onDispose { if (saved) focus.restoreFocusedChild() }
    }
    val ime = WindowInsets.ime
    val coveredIme = remember(covered, ime) { if (covered) KeyboardLeavingInsets(ime) else null }
    Box(Modifier.fillMaxSize().onGloballyPositioned { sheetPane.host = it.boundsInRoot() }) {
        Box(
            Modifier.fillMaxSize().focusRequester(focus)
                .focusProperties { onEnter = { if (covered) cancelFocusChange() } }.focusGroup()
                .then(if (coveredIme != null) Modifier.clearAndSetSemantics { }.consumeWindowInsets(coveredIme) else Modifier),
        ) {
            CompositionLocalProvider(
                LocalSheetPresentations provides presentations,
                LocalSheetPane provides sheetPane,
                content = content,
            )
        }
        presentations.forEach { presentation ->
            androidx.compose.runtime.key(presentation) { presentation.content() }
        }
    }
}

/**
 * What a covered screen doesn't see of [ime]: the keys above the lowest they've been since the
 * sheet came up. A keyboard leaving as the sheet opens is seen to its end, so a docked composer
 * rides down with it; a keyboard the sheet's own field raises is never seen.
 */
private class KeyboardLeavingInsets(private val ime: WindowInsets) : WindowInsets {
    private var lowest = Int.MAX_VALUE

    override fun getLeft(density: Density, layoutDirection: LayoutDirection) = 0
    override fun getTop(density: Density) = 0
    override fun getRight(density: Density, layoutDirection: LayoutDirection) = 0
    override fun getBottom(density: Density): Int {
        val bottom = ime.getBottom(density)
        if (bottom < lowest) lowest = bottom
        return bottom - lowest
    }
}

/**
 * The same M3 modal surface without a new Dialog/ViewRoot on every show. Home hosts it above
 * all its chrome; embedded composers without a full-window host keep the native dialog.
 * M3 owns anchors, nested scroll, predictive back, drag dismissal, semantics and IME insets.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun OpenCodeBottomSheet(
    onDismissRequest: () -> Unit,
    sheetState: SheetState,
    modifier: Modifier = Modifier,
    dragHandle: @Composable () -> Unit = { OpenCodeSheetHandle() },
    content: @Composable ColumnScope.() -> Unit,
) {
    val presentations = LocalSheetPresentations.current
    if (presentations == null) {
        ModalBottomSheet(
            onDismissRequest,
            modifier,
            sheetState,
            shape = OpenCodeShape.sheetTop,
            dragHandle = dragHandle,
            content = content,
        )
        return
    }
    // Preserve the presenting session's dependencies, lifecycle and typography at the host.
    val locals by rememberUpdatedState(currentCompositionLocalContext)
    val currentContent by rememberUpdatedState<@Composable () -> Unit> {
        InWindowSheet(onDismissRequest, sheetState, modifier, dragHandle, content)
    }
    val presentation = remember { SheetPresentation { CompositionLocalProvider(locals) { currentContent() } } }
    DisposableEffect(presentations, presentation) {
        presentations.add(presentation)
        onDispose { presentations.remove(presentation) }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun InWindowSheet(
    onDismissRequest: () -> Unit,
    sheetState: SheetState,
    modifier: Modifier,
    dragHandle: @Composable () -> Unit,
    content: @Composable ColumnScope.() -> Unit,
) {
    val scope = rememberCoroutineScope()
    val dismiss by rememberUpdatedState(onDismissRequest)
    // M3 enables predictive Back only once currentValue leaves Hidden; until then keep Back from
    // reaching the Activity.
    BackHandler(enabled = !sheetState.isVisible) {
        scope.launch { sheetState.hide(); if (!sheetState.isVisible) dismiss() }
    }
    // Match ModalBottomSheet's top-inset consumption without reducing the anchor space:
    // medium stays at half the window even when the IME appears; only its content is inset.
    val offsetInsets = remember(sheetState) {
        object : WindowInsets {
            override fun getLeft(density: Density, layoutDirection: LayoutDirection) = 0
            override fun getTop(density: Density) =
                runCatching { sheetState.requireOffset().toInt().coerceAtLeast(0) }.getOrDefault(0)
            override fun getRight(density: Density, layoutDirection: LayoutDirection) = 0
            override fun getBottom(density: Density) = 0
        }
    }
    val scrimAlpha by animateFloatAsState(
        if (sheetState.targetValue == SheetValue.Hidden) 0f else 1f,
        MaterialTheme.motionScheme.defaultEffectsSpec(),
        label = "sheetScrim",
    )
    val sheetPane = LocalSheetPane.current
    Box(Modifier.fillMaxSize().semantics { isTraversalGroup = true }) {
        Scrim(
            contentDescription = stringResource(androidx.compose.ui.R.string.close_sheet),
            onClick = { scope.launch { sheetState.hide(); if (!sheetState.isVisible) dismiss() } },
            alpha = { scrimAlpha },
            color = BottomSheetDefaults.ScrimColor,
        )
        Box(Modifier.fillMaxSize().statusBarsPadding().inPane(sheetPane)) {
            BottomSheet(
                modifier = modifier.align(Alignment.TopCenter).consumeWindowInsets(offsetInsets),
                state = sheetState,
                onDismissRequest = onDismissRequest,
                maxWidth = sheetPane?.columnWidth ?: BottomSheetDefaults.SheetMaxWidth,
                shape = OpenCodeShape.sheetTop,
                dragHandle = dragHandle,
                contentWindowInsets = { BottomSheetDefaults.modalWindowInsets },
                tonalElevation = 0.dp,
                content = content,
            )
        }
    }
    EscapeHandler { scope.launch { sheetState.hide(); if (!sheetState.isVisible) dismiss() } }
    LaunchedEffect(sheetState) {
        snapshotFlow { sheetState.hasExpandedState }.first { it }
        sheetState.show()
    }
}

/** Narrows the sheet's room to the pane's columns; without a pane it keeps the whole host. */
private fun Modifier.inPane(sheetPane: SheetPane?): Modifier = layout { measurable, constraints ->
    val host = sheetPane?.host
    val pane = sheetPane?.pane
    var left = 0
    var width = constraints.maxWidth
    if (host != null && pane != null && pane.width > 0f) {
        left = (pane.left - host.left).toInt().coerceIn(0, constraints.maxWidth - 1)
        width = pane.width.toInt().coerceIn(1, constraints.maxWidth - left)
    }
    val placeable = measurable.measure(constraints.copy(minWidth = width, maxWidth = width))
    layout(constraints.maxWidth, constraints.maxHeight) { placeable.place(left, 0) }
}

private class EscapeHandlers(val original: Window.Callback) {
    val handlers = mutableListOf<() -> Unit>()
}

private val escapeHandlers = WeakHashMap<Window, EscapeHandlers>()

/**
 * A hardware Escape calls [onEscape] while [enabled]; the newest handler takes it. Read at the
 * window, ahead of its views, because Compose sends keys only to the focused node and focus may be
 * cleared or in a non-focusable popup.
 */
@Composable
fun EscapeHandler(enabled: Boolean = true, onEscape: () -> Unit) {
    val window = LocalActivity.current?.window ?: return
    val current by rememberUpdatedState(onEscape)
    DisposableEffect(window, enabled) {
        if (!enabled) return@DisposableEffect onDispose { }
        val handler = { current() }
        val entry = escapeHandlers.getOrPut(window) {
            val original = window.callback
            EscapeHandlers(original).also { entry ->
                window.callback = object : Window.Callback by original {
                    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
                        val top = entry.handlers.lastOrNull()
                        if (top == null || event.keyCode != KeyEvent.KEYCODE_ESCAPE) return original.dispatchKeyEvent(event)
                        if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) top()
                        return true
                    }
                }
            }
        }
        entry.handlers += handler
        onDispose {
            entry.handlers.remove(handler)
            if (entry.handlers.isEmpty()) {
                window.callback = entry.original
                escapeHandlers.remove(window)
            }
        }
    }
}
