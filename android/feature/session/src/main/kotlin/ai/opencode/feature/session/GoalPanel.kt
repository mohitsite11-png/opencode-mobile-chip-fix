package ai.opencode.feature.session

import ai.opencode.core.strings.localized
import ai.opencode.core.ui.AccessibilityFocusRequest
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.accessibilityFocusRequest
import ai.opencode.core.R as CoreR
import ai.opencode.feature.transcript.list.TranscriptBorrowedDrag
import ai.opencode.server.model.OpenCodeGoal
import androidx.annotation.StringRes
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

// The session's goal above the composer, as the desktop's goal pill and popover show it: a capsule
// beside background work's, and a panel that opens out of it the same way.

@get:StringRes
private val OpenCodeGoal.Status.capsuleLabel: Int
    get() = when (this) {
        OpenCodeGoal.Status.Active -> R.string.session_goal_following
        OpenCodeGoal.Status.Paused -> R.string.session_goal_paused
        OpenCodeGoal.Status.Complete -> R.string.session_goal_reached
    }

/**
 * The goal capsule's place in the composer pill row: its size, invisible. [GoalPresentation] draws
 * the capsule. Put [backgroundActivityAnchor] on this.
 */
@Composable
fun GoalCapsuleSpace(status: OpenCodeGoal.Status, modifier: Modifier = Modifier) {
    GoalCapsuleLabel(
        status = status,
        modifier = modifier.padding(vertical = BackgroundWorkMotion.capsuleInset.dp).alpha(0f).clearAndSetSemantics { },
        glyph = { Spacer(Modifier.size(GOAL_GLYPH_SIZE)) },
    )
}

@Composable
private fun GoalCapsuleLabel(status: OpenCodeGoal.Status, modifier: Modifier, glyph: @Composable () -> Unit) {
    CapsuleLabel(modifier, glyphWidth = GOAL_GLYPH_SIZE.value, leading = glyph) {
        Text(
            stringResource(status.capsuleLabel),
            modifier = Modifier.offset(y = BackgroundWorkTunables.countNudge.dp),
            style = countsStyle,
            maxLines = 1,
            softWrap = false,
        )
    }
}

/**
 * The goal capsule and its panel, opened and closed as [BackgroundWorkPresentation]'s are.
 *
 * @param anchor the capsule's place, shared with [GoalCapsuleSpace].
 * @param goal the session's goal; null leaves no capsule.
 * @param isSending a button's command is on its way: the buttons wait.
 * @param isPaused the session is covered: the glyph holds still.
 */
@Composable
fun GoalPresentation(
    anchor: BackgroundWorkAnchor,
    sessionID: String?,
    goal: OpenCodeGoal?,
    isSending: Boolean,
    isPresented: Boolean,
    onPresentedChange: (Boolean) -> Unit,
    onCommand: (GoalCommand) -> Unit,
    modifier: Modifier = Modifier,
    capsuleModifier: Modifier = Modifier,
    isCovered: Boolean = false,
    isPaused: Boolean = false,
    inCall: Boolean = false,
    transcript: TranscriptBorrowedDrag? = null,
    onToggle: () -> Unit = {},
    onTapElsewhere: (Offset) -> Unit = {},
    content: @Composable () -> Unit,
) {
    CapsulePresentation(
        anchor = anchor,
        sessionID = sessionID,
        value = goal,
        isPresented = isPresented,
        onPresentedChange = onPresentedChange,
        summary = { localized(it.status.capsuleLabel) },
        showLabel = stringResource(R.string.session_goal_show_label),
        capsuleTag = "goal-capsule",
        panelTag = "goal-panel",
        capsule = {
            GoalCapsuleLabel(it.status, Modifier.clearAndSetSemantics { }) {
                GoalGlyph(it.status, key = sessionID?.let { id -> "goal|$id" }, isPaused = isPaused)
            }
        },
        panel = {
            GoalPanel(
                goal = it,
                isSending = isSending,
                isLive = isShowing && !isPaused,
                onCommand = { command -> if (canAct) onCommand(command) },
                scrollState = scrollState,
                animatesSize = isOpen,
                focusRequest = focusRequest,
            )
        },
        modifier = modifier,
        capsuleModifier = capsuleModifier,
        isCovered = isCovered,
        inCall = inCall,
        transcript = transcript,
        onToggle = onToggle,
        onTapElsewhere = onTapElsewhere,
        content = content,
    )
}

/**
 * The goal as a row like the other panels': its glyph, where it stands and its controls, over the
 * objective and why. [GoalPresentation] supplies its surface and place.
 *
 * @param isLive the glyph runs.
 * @param scrollState the objective's scroll position; it scrolls once it outgrows the panel.
 * @param animatesSize a change of status moves the panel's top instead of jumping.
 */
@Composable
private fun GoalPanel(
    goal: OpenCodeGoal,
    isSending: Boolean,
    isLive: Boolean,
    onCommand: (GoalCommand) -> Unit,
    scrollState: ScrollState,
    animatesSize: Boolean,
    focusRequest: AccessibilityFocusRequest?,
) {
    val colors = OpenCodeTheme.colors
    val resize = if (animatesSize) Modifier.animateContentSize(BackgroundWorkMotion.resize(), Alignment.BottomStart) else Modifier
    Column(resize.width(IntrinsicSize.Max).widthIn(max = BackgroundWorkMotion.panelMaxWidth.dp)) {
        Row(
            Modifier.fillMaxWidth().height(SideQuestionMetrics.head).padding(start = SideQuestionMetrics.leading, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            GoalGlyph(goal.status, isPaused = !isLive)
            Spacer(Modifier.width(SideQuestionMetrics.glyphGap))
            Text(
                stringResource(goal.status.capsuleLabel),
                modifier = Modifier.weight(1f).accessibilityFocusRequest(focusRequest),
                color = colors.text,
                style = OpenCodeTextStyles.subheadline.copy(fontWeight = FontWeight.Medium),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (goal.status == OpenCodeGoal.Status.Active) {
                GoalButton(stringResource(R.string.session_goal_pause), SFSymbol.PauseFill, !isSending) { onCommand(GoalCommand.Pause) }
            }
            if (goal.status == OpenCodeGoal.Status.Paused) {
                GoalButton(stringResource(R.string.session_goal_resume), SFSymbol.PlayFill, !isSending) { onCommand(GoalCommand.Resume) }
            }
            val clearLabel = if (goal.status == OpenCodeGoal.Status.Complete) CoreR.string.common_dismiss else R.string.session_goal_clear
            GoalButton(stringResource(clearLabel), SFSymbol.Xmark, !isSending) { onCommand(GoalCommand.Clear) }
        }
        Column(
            Modifier
                .weight(1f, fill = false)
                .verticalScroll(scrollState)
                .padding(start = SideQuestionMetrics.leading + GOAL_GLYPH_SIZE + SideQuestionMetrics.glyphGap, end = SideQuestionMetrics.leading, bottom = 12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(goal.objective, color = colors.text, style = OpenCodeTextStyles.subheadline)
            val reason = goal.reason
            if (!reason.isNullOrBlank()) {
                Text(reason, color = colors.secondaryText, style = OpenCodeTextStyles.footnote)
            }
        }
    }
}

@Composable
private fun GoalButton(label: String, symbol: SFSymbol, enabled: Boolean, onClick: () -> Unit) {
    PanelRowButton(null, onClick, Modifier.semantics { contentDescription = label }, enabled = enabled, symbol = symbol)
}