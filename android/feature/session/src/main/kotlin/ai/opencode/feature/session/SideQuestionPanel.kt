package ai.opencode.feature.session

import ai.opencode.core.R as CoreR
import ai.opencode.core.motion.Motion
import ai.opencode.core.motion.MotionPhase
import ai.opencode.core.motion.rememberReduceMotion
import ai.opencode.core.strings.localized
import ai.opencode.core.ui.AccessibilityFocusRequest
import ai.opencode.core.ui.OpenCodeSecondaryButton
import ai.opencode.core.ui.OpenCodeSurfaces
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.accessibilityFocusRequest
import ai.opencode.feature.composer.sideQuestionCommand
import ai.opencode.feature.session.agentactivity.SideQuestionMark
import ai.opencode.feature.session.agentactivity.SideQuestionMarkModel
import ai.opencode.feature.session.agentactivity.SideQuestionMarkModels
import ai.opencode.feature.session.header.titleBreathing
import ai.opencode.feature.transcript.list.TranscriptBorrowedDrag
import ai.opencode.feature.transcript.markdown.rememberMarkdownBlocks
import ai.opencode.feature.transcript.markdown.ui.MarkdownBlocksView
import androidx.annotation.StringRes
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.SizeTransform
import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import kotlin.math.min

// `/btw`'s questions above the composer: a capsule beside background work's and the goal's, and a
// panel that opens out of it the same way, with a row for each question and one answer open.

internal object SideQuestionMetrics {
    val head = 44.dp
    val leading = 14.dp
    val glyphGap = 10.dp

    /** An answer's edge softens where more of it waits. */
    val fadeAbove = 16.dp
    val fadeBelow = 40.dp
}

@get:StringRes
private val SideQuestionSummary.label: Int
    get() = when {
        look.shape == SideQuestionMark.Shape.answering -> R.string.session_btw_summary_answering
        look.shape == SideQuestionMark.Shape.failed -> R.string.session_btw_summary_failed
        look.isUnread -> R.string.session_btw_summary_unread
        else -> R.string.session_btw_summary
    }

/**
 * The side questions' capsule's place in the composer pill row: its size, invisible.
 * [SideQuestionPresentation] draws the capsule. Put [backgroundActivityAnchor] on this.
 */
@Composable
fun SideQuestionCapsuleSpace(modifier: Modifier = Modifier) {
    SideQuestionCapsuleLabel(modifier.padding(vertical = BackgroundWorkMotion.capsuleInset.dp).alpha(0f).clearAndSetSemantics { }) {
        Spacer(Modifier.size(GOAL_GLYPH_SIZE))
    }
}

@Composable
private fun SideQuestionCapsuleLabel(modifier: Modifier, glyph: @Composable () -> Unit) {
    CapsuleLabel(modifier, glyphWidth = GOAL_GLYPH_SIZE.value, leading = glyph) {
        Text(
            sideQuestionCommand,
            modifier = Modifier.offset(y = BackgroundWorkTunables.countNudge.dp),
            style = countsStyle,
            maxLines = 1,
            softWrap = false,
        )
    }
}

/**
 * The side-question glyph on the orb's LED disc (`SideQuestionMark`): dots lifting in turn while the
 * model answers, two lines of text once it has (blue until the answer is opened), and an
 * exclamation mark when it couldn't.
 *
 * @param key keeps the motion across remounts; without one the glyph has a model of its own.
 */
@Composable
private fun SideQuestionGlyph(look: SideQuestionMark.Look, modifier: Modifier = Modifier, key: String? = null, isPaused: Boolean = false) {
    val localModel = remember { SideQuestionMarkModel() }
    val model = if (key != null) remember(key) { SideQuestionMarkModels.model(key) } else localModel
    SteppedGlyph(look, model, { model.isResting }, model::advance, modifier, GOAL_GLYPH_SIZE, isPaused)
}

/**
 * The side questions' capsule and its panel, opened and closed as [BackgroundWorkPresentation]'s are.
 *
 * @param anchor the capsule's place, shared with [SideQuestionCapsuleSpace].
 * @param questions the session's side questions, oldest first; none leaves no capsule.
 * @param onRead a question's answer or failure has been shown.
 * @param isPaused the session is covered: the glyphs hold still.
 */
@Composable
fun SideQuestionPresentation(
    anchor: BackgroundWorkAnchor,
    sessionID: String?,
    questions: List<SideQuestion>,
    isPresented: Boolean,
    onPresentedChange: (Boolean) -> Unit,
    onRead: (String) -> Unit,
    onRetry: (String) -> Unit,
    onCopy: (String) -> Unit,
    onForget: (String) -> Unit,
    modifier: Modifier = Modifier,
    capsuleModifier: Modifier = Modifier,
    isCovered: Boolean = false,
    isPaused: Boolean = false,
    inCall: Boolean = false,
    transcript: TranscriptBorrowedDrag? = null,
    onToggle: () -> Unit = {},
    content: @Composable () -> Unit,
) {
    CapsulePresentation(
        anchor = anchor,
        sessionID = sessionID,
        value = questions.takeIf { it.isNotEmpty() },
        isPresented = isPresented,
        onPresentedChange = onPresentedChange,
        summary = { shown -> shown.summary?.let { localized(it.label) } ?: "" },
        showLabel = stringResource(R.string.session_btw_show_label),
        capsuleTag = "side-questions-capsule",
        panelTag = "side-questions-panel",
        capsule = { shown ->
            SideQuestionCapsuleLabel(Modifier.clearAndSetSemantics { }) {
                val look = shown.summary?.look
                if (look != null) SideQuestionGlyph(look, key = sessionID?.let { "btw|$it" }, isPaused = isPaused)
            }
        },
        panel = { shown ->
            SideQuestionPanel(
                questions = shown,
                maxHeight = maxHeight,
                isShowing = isShowing,
                isOpen = isOpen,
                isLive = isShowing && !isPaused,
                scrollState = scrollState,
                focusRequest = focusRequest,
                onRead = onRead,
                onRetry = { if (canAct) onRetry(it) },
                onCopy = { if (canAct) onCopy(it) },
                onForget = { if (canAct) onForget(it) },
            )
        },
        modifier = modifier,
        capsuleModifier = capsuleModifier,
        isCovered = isCovered,
        inCall = inCall,
        transcript = transcript,
        onToggle = onToggle,
        content = content,
    )
}

/** The panel's rows: a question that was forgotten keeps its row until the row has closed. */
@Stable
private class SideQuestionRows(questions: List<SideQuestion>) {
    class Row(question: SideQuestion, isEntered: Boolean) {
        val id = question.id
        var question by mutableStateOf(question)
        val presence = MutableTransitionState(isEntered).apply { targetState = true }
        val isGone: Boolean get() = presence.isIdle && !presence.currentState
    }

    val rows = mutableStateListOf<Row>().apply { addAll(questions.map { Row(it, isEntered = true) }) }

    /** [animated]: rows open and close where they stand; otherwise they are there or not at once. */
    fun update(questions: List<SideQuestion>, animated: Boolean) {
        val byID = questions.associateBy { it.id }
        if (!animated) rows.removeAll { it.id !in byID }
        for (row in rows) {
            val question = byID[row.id]
            if (question != null) row.question = question else row.presence.targetState = false
        }
        for (question in questions) {
            if (rows.none { it.id == question.id }) rows.add(Row(question, isEntered = !animated))
        }
    }
}

/** How the panel's rows move: at once while it is parked out of sight, and by a fade alone under Reduce Motion. */
private class RowMotion(private val isAnimated: Boolean, private val reduceMotion: Boolean) {
    fun <T> size(): FiniteAnimationSpec<T> = if (isAnimated && !reduceMotion) BackgroundWorkMotion.resize() else snap()

    fun <T> fade(phase: MotionPhase): FiniteAnimationSpec<T> = if (isAnimated) Motion.swap.animation(phase, reduceMotion) else snap()

    val enter: EnterTransition
        get() = when {
            !isAnimated -> EnterTransition.None
            reduceMotion -> fadeIn(Motion.reducedFadeSpec())
            else -> expandVertically(size(), Alignment.Top) + fadeIn(size())
        }

    val exit: ExitTransition
        get() = when {
            !isAnimated -> ExitTransition.None
            reduceMotion -> fadeOut(Motion.reducedFadeSpec())
            else -> shrinkVertically(size(), Alignment.Top) + fadeOut(size())
        }
}

/**
 * One row per question, oldest first, and one of them open on its answer. [SideQuestionPresentation]
 * supplies its surface and place.
 *
 * @param maxHeight the tallest the panel may stand: the open answer scrolls in what the rows leave of it.
 * @param isShowing open or closing; parked out of sight, the panel already stands on what it will open to.
 * @param scrollState the panel's own scroll: the rows never outgrow it, and a pull down on one closes the panel.
 */
@Composable
private fun SideQuestionPanel(
    questions: List<SideQuestion>,
    maxHeight: Dp,
    isShowing: Boolean,
    isOpen: Boolean,
    isLive: Boolean,
    scrollState: ScrollState,
    focusRequest: AccessibilityFocusRequest?,
    onRead: (String) -> Unit,
    onRetry: (String) -> Unit,
    onCopy: (String) -> Unit,
    onForget: (String) -> Unit,
) {
    val reduceMotion = rememberReduceMotion()
    val motion = remember(isShowing, reduceMotion) { RowMotion(isShowing, reduceMotion) }
    val rows = remember { SideQuestionRows(questions) }
    LaunchedEffect(questions) { rows.update(questions, animated = isShowing) }
    LaunchedEffect(rows) {
        snapshotFlow { rows.rows.filter { it.isGone } }.collect { rows.rows.removeAll(it) }
    }

    // It opens on the newest answer nobody has seen, or else the newest question.
    val newest = questions.lastOrNull()?.id
    val opensOn = questions.lastOrNull { it.isUnread }?.id ?: newest
    var held by remember(isShowing) { mutableStateOf(opensOn) }
    val expanded = (if (isShowing) held else opensOn).takeIf { id -> questions.any { it.id == id } } ?: newest

    val unread = questions.firstOrNull { it.id == expanded && it.isUnread }?.id
    LaunchedEffect(unread, isOpen) { if (isOpen && unread != null) onRead(unread) }

    val bodyMax by animateDpAsState(maxHeight - SideQuestionMetrics.head * questions.size, motion.size(), label = "bodyMax")
    // A row that is leaving still stands first until it has gone.
    val firstStaying = rows.rows.firstOrNull { it.presence.targetState }?.id

    Column(Modifier.fillMaxWidth().verticalScroll(scrollState)) {
        rows.rows.forEachIndexed { index, row ->
            key(row.id) {
                AnimatedVisibility(visibleState = row.presence, enter = motion.enter, exit = motion.exit) {
                    SideQuestionRow(
                        question = questions.firstOrNull { it.id == row.id } ?: row.question,
                        isExpanded = row.id == expanded,
                        isFirst = index == 0 || row.id == firstStaying,
                        motion = motion,
                        isShowing = isShowing,
                        isLive = isLive,
                        bodyMax = bodyMax,
                        focusRequest = if (row.id == expanded) focusRequest else null,
                        onExpand = { held = row.id },
                        onRetry = { onRetry(row.id) },
                        onCopy = { onCopy(row.id) },
                        onForget = { onForget(row.id) },
                    )
                }
            }
        }
    }
}

@Composable
private fun SideQuestionRow(
    question: SideQuestion,
    isExpanded: Boolean,
    isFirst: Boolean,
    motion: RowMotion,
    isShowing: Boolean,
    isLive: Boolean,
    bodyMax: Dp,
    focusRequest: AccessibilityFocusRequest?,
    onExpand: () -> Unit,
    onRetry: () -> Unit,
    onCopy: () -> Unit,
    onForget: () -> Unit,
) {
    val colors = OpenCodeTheme.colors
    val stateLabel = stringResource(
        if (isExpanded) R.string.session_background_work_expanded_description else R.string.session_background_work_collapsed_description,
    )
    val forgetLabel = stringResource(R.string.session_btw_forget)
    val line = animateFloatAsState(if (isFirst) 0f else 1f, motion.size(), label = "line")
    Column(Modifier.fillMaxWidth()) {
        Row(
            Modifier
                .fillMaxWidth()
                .height(SideQuestionMetrics.head)
                .drawBehind { drawRect(colors.border, size = Size(size.width, OpenCodeSurfaces.hairline.toPx()), alpha = line.value) }
                .clickable(enabled = !isExpanded, role = Role.Button, onClickLabel = stringResource(R.string.session_btw_show_answer), onClick = onExpand)
                .semantics { stateDescription = stateLabel }
                .padding(start = SideQuestionMetrics.leading, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            // An answer already read steps back.
            val isSettled = !question.isAnswering && !question.isFailed && !question.isUnread
            SideQuestionGlyph(question.look, Modifier.alpha(if (isSettled) 0.6f else 1f), isPaused = !isLive)
            Spacer(Modifier.width(SideQuestionMetrics.glyphGap))
            Text(
                question.question,
                modifier = Modifier.weight(1f).accessibilityFocusRequest(focusRequest),
                color = colors.text,
                style = OpenCodeTextStyles.subheadline.copy(fontWeight = FontWeight.Medium),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            PanelRowButton(null, onForget, Modifier.semantics { contentDescription = forgetLabel })
        }
        AnimatedVisibility(visible = isExpanded, enter = motion.enter, exit = motion.exit) {
            AnimatedContent(
                targetState = question.look.shape,
                transitionSpec = {
                    (fadeIn(motion.fade(MotionPhase.Enter)) togetherWith fadeOut(motion.fade(MotionPhase.Exit))) using
                        SizeTransform { _, _ -> motion.size() }
                },
                contentAlignment = Alignment.TopStart,
                label = "answer",
            ) { shape ->
                Column(
                    Modifier
                        .fillMaxWidth()
                        .heightIn(max = bodyMax)
                        .padding(start = SideQuestionMetrics.leading + GOAL_GLYPH_SIZE + SideQuestionMetrics.glyphGap, end = SideQuestionMetrics.leading, bottom = 12.dp),
                ) {
                    when (shape) {
                        SideQuestionMark.Shape.answering -> Text(
                            stringResource(R.string.session_btw_answering),
                            modifier = Modifier.titleBreathing(active = isLive),
                            color = colors.secondaryText,
                            style = OpenCodeTextStyles.subheadline,
                        )
                        SideQuestionMark.Shape.answered -> SideQuestionAnswer(question, isShowing, onCopy)
                        SideQuestionMark.Shape.failed -> SideQuestionFailure(question.failure, onRetry)
                    }
                }
            }
        }
    }
}

/** The answer, scrolling once it outgrows the panel, over its Copy button and how long it took. */
@Composable
private fun ColumnScope.SideQuestionAnswer(question: SideQuestion, isShowing: Boolean, onCopy: () -> Unit) {
    val scroll = rememberScrollState()
    // Out of sight, it goes back to its top for the next opening.
    LaunchedEffect(isShowing) { if (!isShowing) scroll.scrollTo(0) }
    val blocks = rememberMarkdownBlocks(question.id, question.answer.orEmpty())
    Box(Modifier.weight(1f, fill = false).answerFade(scroll).verticalScroll(scroll)) {
        MarkdownBlocksView(blocks, Modifier.fillMaxWidth(), revealItem = null)
    }
    val copyLabel = stringResource(R.string.session_btw_copy)
    Row(Modifier.padding(top = 6.dp).offset(x = (-8).dp), verticalAlignment = Alignment.CenterVertically) {
        PanelRowButton(null, onCopy, Modifier.semantics { contentDescription = copyLabel }, symbol = SFSymbol.DocOnDoc)
        Text(
            ShellElapsedTimeFormat.compact(question.seconds),
            color = OpenCodeTheme.colors.secondaryText,
            style = OpenCodeTextStyles.caption1.copy(fontFeatureSettings = "tnum"),
        )
    }
}

@Composable
private fun SideQuestionFailure(detail: String?, onRetry: () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(stringResource(R.string.session_btw_failed), color = OpenCodeTheme.colors.text, style = OpenCodeTextStyles.subheadline)
        if (detail != null) {
            Text(detail, color = OpenCodeTheme.colors.secondaryText, style = OpenCodeTextStyles.footnote, maxLines = 4, overflow = TextOverflow.Ellipsis)
        }
        OpenCodeSecondaryButton(stringResource(CoreR.string.common_retry), onRetry, Modifier.padding(top = 6.dp))
    }
}

/** Softens the answer's edges where more of it waits above or below. */
private fun Modifier.answerFade(scroll: ScrollState): Modifier =
    graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }.drawWithContent {
        drawContent()
        val above = min(scroll.value.toFloat(), SideQuestionMetrics.fadeAbove.toPx())
        val below = min((scroll.maxValue - scroll.value).toFloat(), SideQuestionMetrics.fadeBelow.toPx())
        if (above > 0f) {
            drawRect(
                Brush.verticalGradient(listOf(Color.Transparent, Color.Black), startY = 0f, endY = above),
                size = Size(size.width, above),
                blendMode = BlendMode.DstIn,
            )
        }
        if (below > 0f) {
            drawRect(
                Brush.verticalGradient(listOf(Color.Black, Color.Transparent), startY = size.height - below, endY = size.height),
                topLeft = Offset(0f, size.height - below),
                size = Size(size.width, below),
                blendMode = BlendMode.DstIn,
            )
        }
    }
