package ai.opencode.feature.settings.onboarding

import ai.opencode.core.R as CoreR
import ai.opencode.core.ui.SFSymbol
import ai.opencode.feature.settings.R
import ai.opencode.feature.settings.servers.QRCameraPreview
import androidx.activity.compose.LocalActivity
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.view.WindowCompat
import kotlin.math.max
import kotlinx.coroutines.delay

/** The scanner: the live camera under the field, or why there's no camera, with Cancel at the top. */
@Composable
internal fun ResonanceScanPage(
    screen: ResonanceScreen,
    palette: ResonancePalette,
    layout: ResonancePageLayout,
    send: (ResonanceFeature.Action) -> Unit,
    onPasteLink: () -> Unit,
    onOverflow: () -> Unit,
) {
    val camera = screen.camera
    val hasCameraLayout = camera == null || camera == CameraAccess.authorized || camera == CameraAccess.notDetermined
    val cancel = stringResource(CoreR.string.common_cancel)
    val title = stringResource(R.string.settings_resonance_scan_code)
    val pasteLink = stringResource(R.string.settings_resonance_paste_link)
    val onCancel = { send(ResonanceFeature.Action.CancelScanTapped) }

    if (hasCameraLayout) {
        val hint = screen.scanProblem ?: stringResource(R.string.settings_resonance_scan_hint)
        val hintColor = if (screen.scanProblem != null) palette.problem else palette.fg2
        val hintText: @Composable () -> Unit = {
            Text(
                hint,
                style = ResonanceText.body,
                color = hintColor,
                textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth().padding(horizontal = 32.dp),
            )
        }
        val paste: @Composable () -> Unit = {
            ResonancePillButton(pasteLink, palette, onClick = onPasteLink, symbol = SFSymbol.DocOnClipboard)
        }
        if (!layout.flowing) {
            ResonancePinnedPage(
                geometry = layout.geometry,
                bottomPadding = layout.bottomPadding + 14.dp,
                bodyTop = layout.geometry.bottomAnchored(ResonanceGeometry.design(ResonanceFieldPage.scanLive).textTop),
                onOverflow = onOverflow,
                top = { ResonanceNavRow(title, cancel, palette, onCancel) },
                actions = { ResonanceActions { paste() } },
                body = hintText,
            )
        } else {
            ResonanceFlowPage(
                geometry = layout.geometry,
                bottomPadding = layout.bottomPadding,
                reservesMark = false,
                top = { ResonanceNavRow(title, cancel, palette, onCancel, inset = 0.dp) },
                actions = {
                    hintText()
                    Spacer(Modifier.heightIn(min = 4.dp))
                    paste()
                },
            ) {}
        }
        return
    }

    val denied = camera == CameraAccess.denied
    val messageTitle = stringResource(if (denied) R.string.settings_resonance_camera_off_title else R.string.settings_resonance_no_camera_title)
    val messageText = screen.scanProblem
        ?: stringResource(if (denied) R.string.settings_resonance_camera_off_message else R.string.settings_resonance_no_camera_message)
    val message: @Composable () -> Unit = {
        ResonanceMessage(messageTitle, palette, subtitle = messageText, subtitleIsProblem = screen.scanProblem != null)
    }
    val actions: @Composable () -> Unit = {
        ResonanceActions {
            if (denied) {
                ResonancePrimaryButton(stringResource(CoreR.string.common_open_settings), palette, onClick = { send(ResonanceFeature.Action.OpenSettingsTapped) })
                ResonanceQuietButton(pasteLink, palette, onClick = onPasteLink)
            } else {
                ResonancePrimaryButton(pasteLink, palette, onClick = onPasteLink, symbol = SFSymbol.DocOnClipboard)
            }
        }
    }
    if (!layout.flowing) {
        ResonancePinnedPage(
            geometry = layout.geometry,
            bottomPadding = layout.bottomPadding,
            bodyTop = layout.geometry.bottomAnchored(ResonanceGeometry.design(ResonanceFieldPage.scanNoCamera).textTop),
            onOverflow = onOverflow,
            top = { ResonanceCancelRow(cancel, palette, onCancel) },
            actions = actions,
            body = message,
        )
    } else {
        ResonanceFlowPage(
            geometry = layout.geometry,
            bottomPadding = layout.bottomPadding,
            reservesMark = true,
            top = { ResonancePillButton(cancel, palette, onClick = onCancel) },
            actions = {
                if (denied) {
                    ResonancePrimaryButton(stringResource(CoreR.string.common_open_settings), palette, onClick = { send(ResonanceFeature.Action.OpenSettingsTapped) })
                    ResonanceQuietButton(pasteLink, palette, onClick = onPasteLink)
                } else {
                    ResonancePrimaryButton(pasteLink, palette, onClick = onPasteLink, symbol = SFSymbol.DocOnClipboard)
                }
            },
        ) { message() }
    }
}

/** Cancel at the leading edge and the page's title centred, in one 48 dp row. */
@Composable
internal fun ResonanceNavRow(title: String, cancel: String, palette: ResonancePalette, onCancel: () -> Unit, inset: Dp = 16.dp) {
    ResonanceNavBar(
        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = inset),
        leading = { ResonancePillButton(cancel, palette, onClick = onCancel) },
        title = {
            Text(
                title,
                style = ResonanceText.navTitle,
                color = palette.fg,
                textAlign = TextAlign.Center,
                modifier = Modifier.semantics { heading() },
            )
        },
    )
}

/** Cancel alone at the leading edge. */
@Composable
internal fun ResonanceCancelRow(cancel: String, palette: ResonancePalette, onCancel: () -> Unit) {
    Box(Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = 16.dp), contentAlignment = Alignment.CenterStart) {
        ResonancePillButton(cancel, palette, onClick = onCancel)
    }
}

/**
 * The live camera with its vignette and viewfinder, under the field. The camera starts once the
 * page has moved in, and fades up from the dark base when its first frame arrives.
 */
@Composable
internal fun ResonanceCameraLayer(
    visible: Boolean,
    isLocked: Boolean,
    geometry: ResonanceGeometry,
    reduceMotion: Boolean,
    onCode: (String) -> Unit,
) {
    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(ResonanceTunables.enter.animation(reduceMotion)),
        exit = fadeOut(ResonanceTunables.exit.animation(reduceMotion)),
    ) {
        Box(Modifier.fillMaxSize().background(CameraBase).clearAndSetSemantics {}) {
            var running by remember { mutableStateOf(false) }
            var streaming by remember { mutableStateOf(false) }
            val shown = remember { Animatable(0f) }
            LaunchedEffect(Unit) {
                delay(CAMERA_START_DELAY_MS)
                running = true
            }
            LaunchedEffect(streaming) {
                if (streaming) shown.animateTo(1f, ResonanceTunables.enter.animation(reduceMotion))
            }
            QRCameraPreview(
                isRunning = running,
                embedded = true,
                onStreaming = { streaming = true },
                onScanned = onCode,
                modifier = Modifier.fillMaxSize().graphicsLayer { alpha = shown.value },
            )
            Box(Modifier.fillMaxSize().resonanceVignette())
            ResonanceViewfinder(isLocked, geometry, reduceMotion)
        }
    }
}

private val CameraBase = Color(0xFF0B0B0C)
private const val CAMERA_START_DELAY_MS = 280L

private fun Modifier.resonanceVignette(): Modifier = drawWithCache {
    val center = Offset(size.width / 2f, size.height * 0.46f)
    val radiusX = max(1f, size.width * 0.6f)
    val stretch = max(0.05f, size.height * 0.35f / radiusX)
    val brush = Brush.radialGradient(
        0.4f to Color.Transparent,
        1f to Color.Black.copy(alpha = 0.55f),
        center = center,
        radius = radiusX,
    )
    val cover = size.height / stretch
    onDrawBehind {
        scale(scaleX = 1f, scaleY = stretch, pivot = center) {
            drawRect(brush, topLeft = Offset(0f, center.y - cover), size = Size(size.width, cover * 2f))
        }
    }
}

/** The square the code goes in: the dim around it, its four corners, and a tighter square once a code locks. */
@Composable
private fun ResonanceViewfinder(isLocked: Boolean, geometry: ResonanceGeometry, reduceMotion: Boolean) {
    val scale = remember { Animatable(if (isLocked) LOCKED_SCALE else 1f) }
    LaunchedEffect(isLocked, reduceMotion) {
        val target = if (isLocked) LOCKED_SCALE else 1f
        if (reduceMotion) scale.snapTo(target) else scale.animateTo(target, ResonanceTunables.thumb.spec())
    }
    val centerX = geometry.midX
    val centerY = geometry.placement(ResonanceFieldPage.scanLive).markY
    Box(
        Modifier.fillMaxSize().drawWithCache {
            val side = VIEWFINDER_SIDE.dp.toPx()
            val radius = VIEWFINDER_RADIUS.dp.toPx()
            val center = Offset(centerX.dp.toPx(), centerY.dp.toPx())
            val hole = Rect(center.x - side / 2f, center.y - side / 2f, center.x + side / 2f, center.y + side / 2f)
            val dim = Path().apply {
                fillType = PathFillType.EvenOdd
                addRect(Rect(-size.width, -size.height, size.width * 2f, size.height * 2f))
                addRoundRect(RoundRect(hole, CornerRadius(radius)))
            }
            val strokeWidth = 2.5.dp.toPx()
            val inset = strokeWidth / 2f
            val corner = 34.dp.toPx()
            val r = radius - inset
            val box = Rect(hole.left + inset, hole.top + inset, hole.right - inset, hole.bottom - inset)
            val corners = Path().apply {
                moveTo(box.left, box.top + corner)
                lineTo(box.left, box.top + r)
                arcTo(Rect(box.left, box.top, box.left + 2 * r, box.top + 2 * r), 180f, 90f, false)
                lineTo(box.left + corner, box.top)
                moveTo(box.right - corner, box.top)
                lineTo(box.right - r, box.top)
                arcTo(Rect(box.right - 2 * r, box.top, box.right, box.top + 2 * r), 270f, 90f, false)
                lineTo(box.right, box.top + corner)
                moveTo(box.right, box.bottom - corner)
                lineTo(box.right, box.bottom - r)
                arcTo(Rect(box.right - 2 * r, box.bottom - 2 * r, box.right, box.bottom), 0f, 90f, false)
                lineTo(box.right - corner, box.bottom)
                moveTo(box.left + corner, box.bottom)
                lineTo(box.left + r, box.bottom)
                arcTo(Rect(box.left, box.bottom - 2 * r, box.left + 2 * r, box.bottom), 90f, 90f, false)
                lineTo(box.left, box.bottom - corner)
            }
            val stroke = Stroke(width = strokeWidth, cap = StrokeCap.Round)
            onDrawBehind {
                scale(scale.value, pivot = center) {
                    drawPath(dim, Color.Black.copy(alpha = 0.42f))
                    drawPath(corners, Color.White, style = stroke)
                }
            }
        },
    )
}

private const val VIEWFINDER_SIDE = 248f
private const val VIEWFINDER_RADIUS = 30f
private const val LOCKED_SCALE = 0.94f

/** Light status bar icons over the camera; the app's own again when it goes. */
@Composable
internal fun ResonanceStatusBarEffect(lightIcons: Boolean) {
    val window = LocalActivity.current?.window ?: return
    val insets = remember(window) { WindowCompat.getInsetsController(window, window.decorView) }
    val initial = remember(window) { insets.isAppearanceLightStatusBars }
    LaunchedEffect(lightIcons) { insets.isAppearanceLightStatusBars = lightIcons }
    DisposableEffect(window) { onDispose { insets.isAppearanceLightStatusBars = initial } }
}
