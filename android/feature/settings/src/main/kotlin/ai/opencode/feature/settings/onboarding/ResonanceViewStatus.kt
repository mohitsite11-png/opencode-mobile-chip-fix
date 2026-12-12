package ai.opencode.feature.settings.onboarding

import ai.opencode.core.R as CoreR
import ai.opencode.feature.settings.R
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.VisibilityThreshold
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay

/** Pairing: the words over the field while the computer answers, and Cancel. */
@Composable
internal fun ResonancePairingPage(
    screen: ResonanceScreen,
    palette: ResonancePalette,
    layout: ResonancePageLayout,
    send: (ResonanceFeature.Action) -> Unit,
    onOverflow: () -> Unit,
) {
    val title = stringResource(R.string.settings_resonance_pairing)
    val cancel = stringResource(CoreR.string.common_cancel)
    val onCancel = { send(ResonanceFeature.Action.CancelPairingTapped) }
    if (!layout.flowing) {
        ResonancePinnedPage(
            geometry = layout.geometry,
            bottomPadding = layout.bottomPadding,
            bodyTop = layout.geometry.bottomAnchored(ResonanceGeometry.design(ResonanceFieldPage.pairing).textTop),
            onOverflow = onOverflow,
            actions = { ResonanceActions { ResonanceQuietButton(cancel, palette, onClick = onCancel) } },
        ) {
            ResonanceMessage(title, palette, host = screen.host)
        }
    } else {
        ResonanceFlowPage(
            geometry = layout.geometry,
            bottomPadding = layout.bottomPadding,
            reservesMark = true,
            actions = { ResonanceQuietButton(cancel, palette, onClick = onCancel) },
        ) {
            ResonanceMessage(title, palette, host = screen.host)
        }
    }
}

/** Connected: the computer's name while the app comes in. */
@Composable
internal fun ResonanceConnectedPage(
    screen: ResonanceScreen,
    palette: ResonancePalette,
    layout: ResonancePageLayout,
    onOverflow: () -> Unit,
) {
    val title = stringResource(R.string.settings_resonance_connected, screen.computerName.orEmpty())
    if (!layout.flowing) {
        ResonancePinnedPage(
            geometry = layout.geometry,
            bottomPadding = layout.bottomPadding,
            bodyTop = layout.geometry.bottomAnchored(ResonanceGeometry.design(ResonanceFieldPage.connected).textTop),
            onOverflow = onOverflow,
        ) {
            ResonanceMessage(title, palette, host = screen.host)
        }
    } else {
        ResonanceFlowPage(geometry = layout.geometry, bottomPadding = layout.bottomPadding, reservesMark = true) {
            ResonanceMessage(title, palette, host = screen.host)
        }
    }
}

/**
 * A pairing or connection failure: Cancel at the top, the reason, Try Again and Copy Error
 * Report. A new reason swaps in place.
 */
@Composable
internal fun ResonanceFailurePage(
    screen: ResonanceScreen,
    palette: ResonancePalette,
    layout: ResonancePageLayout,
    send: (ResonanceFeature.Action) -> Unit,
    onCopyErrorReport: () -> Unit,
    onOverflow: () -> Unit,
) {
    val cancel = stringResource(CoreR.string.common_cancel)
    val onCancel = { send(ResonanceFeature.Action.FailureCancelTapped) }
    val title = screen.failureTitle ?: stringResource(R.string.settings_resonance_failure_title)
    val reason = FailureReason(title, screen.failureMessage)
    val shift = with(LocalDensity.current) { 6.dp.roundToPx() }
    val reduceMotion = layout.reduceMotion
    val message: @Composable () -> Unit = {
        AnimatedContent(
            targetState = reason,
            transitionSpec = {
                val fade = fadeIn(ResonanceTunables.enter.animation(reduceMotion))
                val enter = if (reduceMotion) {
                    fade
                } else {
                    fade + slideInVertically(ResonanceTunables.enter.animation(false, visibilityThreshold = IntOffset.VisibilityThreshold)) { shift }
                }
                (enter togetherWith fadeOut(ResonanceTunables.exit.animation(reduceMotion))).using(null)
            },
            modifier = Modifier.fillMaxWidth(),
            label = "resonance.failure",
        ) { shown ->
            ResonanceMessage(shown.title, palette, subtitle = shown.message)
        }
    }
    val tryAgain = stringResource(CoreR.string.common_try_again)
    val actionButtons: @Composable () -> Unit = {
        ResonancePrimaryButton(tryAgain, palette, onClick = { send(ResonanceFeature.Action.TryAgainTapped) })
        if (screen.canCopyErrorReport) ResonanceCopyReportButton(palette, onCopyErrorReport)
    }
    if (!layout.flowing) {
        ResonancePinnedPage(
            geometry = layout.geometry,
            bottomPadding = layout.bottomPadding,
            bodyTop = layout.geometry.bottomAnchored(ResonanceGeometry.design(ResonanceFieldPage.failure).textTop),
            onOverflow = onOverflow,
            top = { ResonanceCancelRow(cancel, palette, onCancel) },
            actions = { ResonanceActions { actionButtons() } },
            body = message,
        )
    } else {
        ResonanceFlowPage(
            geometry = layout.geometry,
            bottomPadding = layout.bottomPadding,
            reservesMark = true,
            top = { ResonancePillButton(cancel, palette, onClick = onCancel) },
            actions = { actionButtons() },
        ) { message() }
    }
}

private data class FailureReason(val title: String, val message: String?)

/** Copy Error Report, reading Copied for a moment after a tap; both labels keep one width. */
@Composable
private fun ResonanceCopyReportButton(palette: ResonancePalette, onCopyErrorReport: () -> Unit) {
    var copies by remember { mutableIntStateOf(0) }
    var copied by remember { mutableStateOf(false) }
    LaunchedEffect(copies) {
        if (copies == 0) return@LaunchedEffect
        copied = true
        delay((ResonanceTunables.copiedHold.value * 1000).toLong())
        copied = false
    }
    val text = if (copied) stringResource(CoreR.string.common_copied) else stringResource(R.string.settings_resonance_copy_error_report)
    ResonanceQuietButton(text, palette, onClick = {
        onCopyErrorReport()
        copies += 1
    })
}
