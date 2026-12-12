package ai.opencode.feature.composer

import ai.opencode.core.motion.Motion
import ai.opencode.core.motion.MotionPhase
import ai.opencode.core.motion.MotionTransition
import ai.opencode.core.motion.MotionTunables
import ai.opencode.core.motion.rememberReduceMotion
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeColors
import ai.opencode.core.ui.OpenCodeTheme
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.AnimationSpec
import androidx.compose.animation.core.snap
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.OutputTransformation
import androidx.compose.foundation.text.input.TextFieldBuffer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.Matrix
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.isTraversalGroup
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.OffsetMapping
import androidx.compose.ui.text.input.TransformedText
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.util.UUID
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.tan

// MARK: - Kind icons

/**
 * Filled wrench (skill), person (subagent), file page (file), speech bubble (session), slash square
 * (command), magnifier (no matches). Every glyph is drawn on a 24 dp grid with even-odd fill at the
 * same optical weight, at 22 dp.
 */
@Composable
fun AutocompleteKindIcon(
    kind: AutocompleteItem.Kind,
    size: Double = 22.0,
    color: Color = OpenCodeTheme.colors.text,
    modifier: Modifier = Modifier,
) {
    val path = remember(kind) { AutocompleteKindPaths.path(kind) }
    Canvas(modifier.size(size.dp).clearAndSetSemantics {}) {
        scale(this.size.width / 24f, pivot = Offset.Zero) {
            drawPath(path, color)
        }
    }
}

/** The 24-unit paths behind [AutocompleteKindIcon]. */
object AutocompleteKindPaths {
    private val cache = HashMap<AutocompleteItem.Kind, Path>()

    /** The glyph for [kind] on the 24-unit grid, even-odd filled. */
    fun path(kind: AutocompleteItem.Kind): Path = synchronized(cache) { cache.getOrPut(kind) { build(kind) } }

    /** A `CGMutablePath`-like builder that tracks the current point for tangent arcs. */
    private class Builder(val path: Path = Path()) {
        var cx = 0f
        var cy = 0f

        fun move(x: Double, y: Double) {
            path.moveTo(x.toFloat(), y.toFloat()); cx = x.toFloat(); cy = y.toFloat()
        }

        fun line(x: Double, y: Double) {
            path.lineTo(x.toFloat(), y.toFloat()); cx = x.toFloat(); cy = y.toFloat()
        }

        fun curve(x: Double, y: Double, c1x: Double, c1y: Double, c2x: Double, c2y: Double) {
            path.cubicTo(c1x.toFloat(), c1y.toFloat(), c2x.toFloat(), c2y.toFloat(), x.toFloat(), y.toFloat())
            cx = x.toFloat(); cy = y.toFloat()
        }

        /**
         * `CGMutablePath.addArc(center:radius:startAngle:endAngle:clockwise:)`: `clockwise = false`
         * sweeps toward increasing angles, `true` toward decreasing ones. Joins with a line from
         * the current point.
         */
        fun arc(centerX: Double, centerY: Double, radius: Double, start: Double, end: Double, clockwise: Boolean) {
            var sweep = end - start
            if (!clockwise) {
                while (sweep < 0) sweep += 2 * PI
            } else {
                while (sweep > 0) sweep -= 2 * PI
            }
            val rect = Rect(
                (centerX - radius).toFloat(),
                (centerY - radius).toFloat(),
                (centerX + radius).toFloat(),
                (centerY + radius).toFloat(),
            )
            path.arcToRad(rect, start.toFloat(), sweep.toFloat(), forceMoveTo = false)
            cx = (centerX + radius * cos(end)).toFloat()
            cy = (centerY + radius * sin(end)).toFloat()
        }

        /** `CGMutablePath.addArc(tangent1End:tangent2End:radius:)`. */
        fun tangentArc(t1x: Double, t1y: Double, t2x: Double, t2y: Double, radius: Double) {
            val p0x = cx.toDouble()
            val p0y = cy.toDouble()
            val v1x = p0x - t1x
            val v1y = p0y - t1y
            val v2x = t2x - t1x
            val v2y = t2y - t1y
            val l1 = hypot(v1x, v1y)
            val l2 = hypot(v2x, v2y)
            if (l1 < 1e-9 || l2 < 1e-9 || radius <= 0) {
                line(t1x, t1y)
                return
            }
            val u1x = v1x / l1
            val u1y = v1y / l1
            val u2x = v2x / l2
            val u2y = v2y / l2
            val cosTheta = (u1x * u2x + u1y * u2y).coerceIn(-1.0, 1.0)
            val theta = kotlin.math.acos(cosTheta)
            if (theta < 1e-6 || abs(theta - PI) < 1e-6) {
                line(t1x, t1y)
                return
            }
            val d = radius / tan(theta / 2)
            val ax = t1x + u1x * d
            val ay = t1y + u1y * d
            val bx = t1x + u2x * d
            val by = t1y + u2y * d
            val bisX = u1x + u2x
            val bisY = u1y + u2y
            val bisL = hypot(bisX, bisY)
            val centerDistance = radius / sin(theta / 2)
            val ccx = t1x + bisX / bisL * centerDistance
            val ccy = t1y + bisY / bisL * centerDistance
            line(ax, ay)
            val start = atan2(ay - ccy, ax - ccx)
            val end = atan2(by - ccy, bx - ccx)
            var sweep = end - start
            while (sweep > PI) sweep -= 2 * PI
            while (sweep < -PI) sweep += 2 * PI
            val rect = Rect((ccx - radius).toFloat(), (ccy - radius).toFloat(), (ccx + radius).toFloat(), (ccy + radius).toFloat())
            path.arcToRad(rect, start.toFloat(), sweep.toFloat(), forceMoveTo = false)
            cx = bx.toFloat(); cy = by.toFloat()
        }

        fun close() = path.close()
    }

    private fun build(kind: AutocompleteItem.Kind): Path {
        val base = Builder()
        when (kind) {
            AutocompleteItem.Kind.Skill -> {
                // Upright adjustable wrench (`d="M10 1.88V5.5a2 2 0 0 0 4 0V1.88A5.5 5.5 0 0 1 13.9 12.16V20.1a1.9 1.9 0 0 1-3.8 0V12.16A5.5 5.5 0 0 1 10 1.88Z"`)
                // rotated 45° around (12, 12), translated (-0.48, -0.22), scaled 1.04.
                val wrench = Builder()
                val hx = 12.0
                val hy = 7.02
                val headRadius = 5.5
                val startRight = atan2(1.88 - hy, 14.0 - hx)
                val endRight = atan2(12.16 - hy, 13.9 - hx)
                val startLeft = atan2(12.16 - hy, 10.1 - hx)
                val endLeft = atan2(1.88 - hy, 10.0 - hx)
                wrench.move(10.0, 1.88)
                wrench.line(10.0, 5.5)
                wrench.arc(12.0, 5.5, 2.0, PI, 0.0, clockwise = true)
                wrench.line(14.0, 1.88)
                wrench.arc(hx, hy, headRadius, startRight, endRight, clockwise = false)
                wrench.line(13.9, 20.1)
                wrench.arc(12.0, 20.1, 1.9, 0.0, PI, clockwise = false)
                wrench.line(10.1, 12.16)
                wrench.arc(hx, hy, headRadius, startLeft, endLeft, clockwise = false)
                wrench.close()
                // T(12,12) · R(45°) · T(-12,-12) · T(-0.48,-0.22) · S(1.04), as CG composes it.
                val angle = PI / 4
                val s = 1.04
                val c = cos(angle)
                val n = sin(angle)
                val matrix = Matrix()
                matrix.values[Matrix.ScaleX] = (s * c).toFloat()
                matrix.values[Matrix.SkewX] = (-s * n).toFloat()
                matrix.values[Matrix.SkewY] = (s * n).toFloat()
                matrix.values[Matrix.ScaleY] = (s * c).toFloat()
                matrix.values[Matrix.TranslateX] = (c * -12.48 - n * -12.22 + 12).toFloat()
                matrix.values[Matrix.TranslateY] = (n * -12.48 + c * -12.22 + 12).toFloat()
                wrench.path.transform(matrix)
                base.path.addPath(wrench.path)
            }

            AutocompleteItem.Kind.Agent -> {
                // `<circle cx="12" cy="7.6" r="4.1"/><path d="M4.6 19.4c0-3.9 3.3-6.4 7.4-6.4s7.4 2.5 7.4 6.4a1.1 1.1 0 0 1-1.1 1.1H5.7a1.1 1.1 0 0 1-1.1-1.1Z"/>`
                base.path.addOval(Rect(12f - 4.1f, 7.6f - 4.1f, 12f + 4.1f, 7.6f + 4.1f))
                base.move(4.6, 19.4)
                base.curve(12.0, 13.0, 4.6, 15.5, 7.9, 13.0)
                base.curve(19.4, 19.4, 16.1, 13.0, 19.4, 15.5)
                base.arc(18.3, 19.4, 1.1, 0.0, PI / 2, clockwise = false)
                base.line(5.7, 20.5)
                base.arc(5.7, 19.4, 1.1, PI / 2, PI, clockwise = false)
                base.close()
            }

            AutocompleteItem.Kind.File -> {
                base.move(7.2, 3.0)
                base.line(13.5, 3.0)
                base.line(13.5, 7.7)
                base.curve(15.1, 9.3, 13.5, 8.6, 14.2, 9.3)
                base.line(19.5, 9.3)
                base.line(19.5, 19.0)
                base.arc(17.5, 19.0, 2.0, 0.0, PI / 2, clockwise = false)
                base.line(7.2, 21.0)
                base.arc(7.2, 19.0, 2.0, PI / 2, PI, clockwise = false)
                base.line(5.2, 5.0)
                base.arc(7.2, 5.0, 2.0, PI, -PI / 2, clockwise = false)
                base.close()

                base.move(15.0, 3.4)
                base.line(19.1, 7.8)
                base.line(15.5, 7.8)
                base.arc(15.5, 7.3, 0.5, PI / 2, PI, clockwise = false)
                base.close()
            }

            AutocompleteItem.Kind.Session -> {
                // Speech bubble: a rounded body with its tail at the lower left, one contour.
                base.move(7.6, 4.0)
                base.tangentArc(20.6, 4.0, 20.6, 16.6, 4.2)
                base.tangentArc(20.6, 16.6, 3.4, 16.6, 4.2)
                base.line(12.4, 16.6)
                base.line(7.4, 20.6)
                base.line(8.2, 16.6)
                base.tangentArc(3.4, 16.6, 3.4, 4.0, 4.2)
                base.tangentArc(3.4, 4.0, 20.6, 4.0, 4.2)
                base.close()
            }

            AutocompleteItem.Kind.Command -> {
                base.path.addRoundRect(RoundRect(3.6f, 3.6f, 3.6f + 16.8f, 3.6f + 16.8f, CornerRadius(4.8f, 4.8f)))
                base.move(13.9, 7.1)
                base.line(15.6, 7.9)
                base.line(10.1, 16.9)
                base.line(8.4, 16.1)
                base.close()
            }

            AutocompleteItem.Kind.Empty -> {
                base.path.addOval(Rect(3.5f, 3.5f, 17.5f, 17.5f))
                base.path.addOval(Rect(6.0f, 6.0f, 15.0f, 15.0f))
                base.move(16.5, 14.8)
                base.line(20.8, 19.1)
                base.arc(19.95, 19.95, 1.2, -PI / 4, 3 * PI / 4, clockwise = false)
                base.line(14.8, 16.5)
                base.close()
            }
        }
        base.path.fillType = PathFillType.EvenOdd
        return base.path
    }
}

// MARK: - Shared colours

private fun rgb(r: Int, g: Int, b: Int) = Color(r, g, b)

// MARK: - Panel

/** The panel's height above the composer bar (dp): its rows up to [ComposerAutocompleteTunables.maxRows] and the top inset; 0 when closed. */
fun autocompletePanelHeight(state: ComposerAutocompleteState): Float {
    if (!state.isOpen) return 0f
    val rows = min(state.rows.size.toDouble(), ComposerAutocompleteTunables.maxRows)
    return (rows * ComposerAutocompleteTunables.rowHeight + ComposerAutocompleteTunables.padding).toFloat()
}

/**
 * [autocompletePanelHeight] as drawn: it opens and closes on the panel springs and follows
 * filtering at once; a change while it is still opening finishes the open at the new height.
 * Under Reduce Motion it never moves; it waits out the fade.
 */
@Composable
fun rememberAutocompletePanelHeight(state: ComposerAutocompleteState): State<Float> {
    val reduceMotion = rememberReduceMotion()
    val height = remember { Animatable(0f) }
    val target = autocompletePanelHeight(state)
    LaunchedEffect(target, reduceMotion) {
        val spec: AnimationSpec<Float> = when {
            reduceMotion && target == 0f -> snap(delayMillis = Motion.millis(MotionTunables.reducedDuration.value))
            reduceMotion -> snap()
            target == 0f -> Motion.panelClose.animation(MotionPhase.Exit)
            height.targetValue == 0f || height.value != height.targetValue -> Motion.panelOpen.animation(MotionPhase.Enter)
            else -> snap()
        }
        height.animateTo(target, spec)
    }
    return remember { derivedStateOf { height.value.coerceAtLeast(0f) } }
}

/**
 * The autocomplete list in the composer surface's panel slot, [height] dp tall
 * ([rememberAutocompletePanelHeight]). The best match sits at the bottom, next to the text; the
 * list scrolls past [ComposerAutocompleteTunables.maxRows] rows.
 */
@Composable
fun ComposerAutocompletePanel(
    state: ComposerAutocompleteState,
    height: () -> Float,
    onSelectRow: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val reduceMotion = rememberReduceMotion()
    var shown by remember { mutableStateOf(state) }
    if (state.isOpen) shown = state
    val suggestionsDescription = stringResource(R.string.composer_autocomplete_suggestions_description)
    Box(
        modifier
            .fillMaxWidth()
            .layout { measurable, constraints ->
                val heightPx = height().dp.roundToPx().coerceAtLeast(0)
                val placeable = measurable.measure(constraints.copy(minHeight = heightPx, maxHeight = heightPx))
                layout(placeable.width, heightPx) { placeable.place(0, 0) }
            }
            .semantics {
                isTraversalGroup = true
                contentDescription = suggestionsDescription
            }
            .testTag("composer-autocomplete-list"),
    ) {
        val transition = MotionTransition.micro(reduceMotion)
        AnimatedVisibility(
            visible = state.isOpen,
            modifier = Modifier.fillMaxSize(),
            enter = transition.enter,
            exit = transition.exit,
        ) {
            AutocompleteList(shown, isActive = state.isOpen, onSelectRow)
        }
    }
}

@Composable
private fun AutocompleteList(
    state: ComposerAutocompleteState,
    isActive: Boolean,
    onSelectRow: (String) -> Unit,
) {
    val isDark = OpenCodeTheme.colors.isDark
    val listState = rememberLazyListState()
    val rows = state.rows

    val firstID = rows.firstOrNull()?.id
    var shownFirstID by remember { mutableStateOf(firstID) }
    if (shownFirstID != firstID) {
        listState.requestScrollToItem(0)
        shownFirstID = firstID
    }
    LaunchedEffect(state.selectedRowID) {
        if (state.userMovedSelection) revealRow(listState, rows.indexOfFirst { it.id == state.selectedRowID })
    }

    val pad = ComposerAutocompleteTunables.padding.dp
    val fade = ComposerAutocompleteTunables.edgeFade.dp
    LazyColumn(
        state = listState,
        reverseLayout = true,
        modifier = Modifier
            .fillMaxSize()
            .padding(start = pad, end = pad, top = pad)
            .graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }
            .drawWithContent {
                drawContent()
                val fadeTop = listState.canScrollForward
                val fadeBottom = listState.canScrollBackward
                if (!fadeTop && !fadeBottom) return@drawWithContent
                val stop = min(fade.toPx() / size.height, 0.5f)
                drawRect(
                    Brush.verticalGradient(
                        0f to Color.Black.copy(alpha = if (fadeTop) 0f else 1f),
                        stop to Color.Black,
                        1f - stop to Color.Black,
                        1f to Color.Black.copy(alpha = if (fadeBottom) 0f else 1f),
                    ),
                    blendMode = BlendMode.DstIn,
                )
            },
    ) {
        items(rows, key = { it.id }) { item ->
            AutocompleteRow(
                item = item,
                isHighlighted = item.id == state.selectedRowID,
                isActive = isActive,
                isDark = isDark,
                onSelect = { onSelectRow(item.id) },
            )
        }
    }
}

/** Scrolls the least that brings the row at [index] fully into view. */
private suspend fun revealRow(listState: LazyListState, index: Int) {
    if (index < 0) return
    val info = listState.layoutInfo
    val row = info.visibleItemsInfo.firstOrNull { it.index == index }
    if (row == null) {
        listState.scrollToItem(index)
        return
    }
    val viewportEnd = info.viewportEndOffset - info.afterContentPadding
    if (row.offset < info.viewportStartOffset) {
        listState.scrollBy((row.offset - info.viewportStartOffset).toFloat())
    } else if (row.offset + row.size > viewportEnd) {
        listState.scrollBy((row.offset + row.size - viewportEnd).toFloat())
    }
}

@Composable
private fun AutocompleteRow(
    item: AutocompleteItem,
    isHighlighted: Boolean,
    isActive: Boolean,
    isDark: Boolean,
    onSelect: () -> Unit,
) {
    val highlight = if (isDark) Color.White.copy(alpha = 0.11f) else Color.Black.copy(alpha = 0.07f)
    val background = if (isHighlighted) highlight else Color.Transparent
    val activatable = item.isSelectable && isActive
    val label = item.accessibilityLabel
    Box(
        Modifier
            .fillMaxWidth()
            .height(ComposerAutocompleteTunables.rowHeight.dp)
            .background(background)
            .clearAndSetSemantics {
                contentDescription = label
                if (activatable) {
                    role = Role.Button
                    selected = isHighlighted
                    onClick { onSelect(); true }
                }
            }
            .clickable(enabled = activatable, interactionSource = null, indication = null, onClick = onSelect)
            .testTag("autocomplete-row-${item.id}"),
    ) {
        AutocompleteRowContent(item, isDark)
    }
}

@Composable
private fun AutocompleteRowContent(item: AutocompleteItem, isDark: Boolean) {
    val colors = OpenCodeTheme.colors
    val isMuted = item.kind == AutocompleteItem.Kind.Empty
    val iconColor = when {
        isMuted -> colors.secondaryText
        isDark -> rgb(214, 214, 218)
        else -> colors.text.copy(alpha = colors.text.alpha * 0.82f)
    }
    val titleColor = when {
        isMuted -> colors.secondaryText
        isDark -> rgb(242, 242, 244)
        else -> colors.text
    }
    val kindColor = if (isDark) rgb(139, 139, 144) else colors.secondaryText
    Row(
        Modifier.fillMaxSize().padding(horizontal = ComposerAutocompleteTunables.rowInset.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        AutocompleteKindIcon(item.kind, ComposerAutocompleteTunables.iconSize, iconColor)
        Spacer(Modifier.width(10.dp))
        // Offers the room to the least flexible text first, an equal share each, so a short command
        // name stays whole and a long description truncates.
        TitleAndLabel(
            title = {
                Text(
                    item.title,
                    style = OpenCodeTextStyles.body,
                    color = titleColor,
                    maxLines = 1,
                    softWrap = false,
                    overflow = TextOverflow.Ellipsis,
                )
            },
            label = if (item.label.isEmpty()) null else ({
                Text(
                    item.label,
                    style = OpenCodeTextStyles.subheadline.copy(fontFeatureSettings = "tnum"),
                    color = kindColor,
                    maxLines = 1,
                    softWrap = false,
                    overflow = TextOverflow.Ellipsis,
                )
            }),
            // HStack(spacing: 10) around Spacer(minLength: 8): at least 10 + 8 + 10.
            gap = 28.dp,
            modifier = Modifier.weight(1f),
        )
    }
}

/**
 * Lays out [title] leading and [label] trailing on one line: the one with the narrower ideal width
 * is offered half the room first and takes what it needs; the other gets the rest. Either truncates
 * only past that.
 */
@Composable
private fun TitleAndLabel(
    title: @Composable () -> Unit,
    label: (@Composable () -> Unit)?,
    gap: androidx.compose.ui.unit.Dp,
    modifier: Modifier = Modifier,
) {
    androidx.compose.ui.layout.Layout(
        contents = listOf(title, label ?: {}),
        modifier = modifier,
    ) { (titles, labels), constraints ->
        val width = constraints.maxWidth
        val t = titles.first()
        val l = labels.firstOrNull()
        if (l == null) {
            val placeable = t.measure(constraints.copy(minWidth = 0))
            return@Layout layout(width, placeable.height) { placeable.place(0, 0) }
        }
        val room = (width - gap.roundToPx()).coerceAtLeast(0)
        val titleIdeal = t.maxIntrinsicWidth(Int.MAX_VALUE)
        val labelIdeal = l.maxIntrinsicWidth(Int.MAX_VALUE)
        val (titleWidth, labelWidth) = if (titleIdeal <= labelIdeal) {
            val first = minOf(titleIdeal, room / 2)
            first to minOf(labelIdeal, room - first)
        } else {
            val first = minOf(labelIdeal, room / 2)
            minOf(titleIdeal, room - first) to first
        }
        val tp = t.measure(androidx.compose.ui.unit.Constraints(maxWidth = titleWidth.coerceAtLeast(0)))
        val lp = l.measure(androidx.compose.ui.unit.Constraints(maxWidth = labelWidth.coerceAtLeast(0)))
        val height = maxOf(tp.height, lp.height)
        layout(width, height) {
            tp.place(0, (height - tp.height) / 2)
            lp.place(width - lp.width, (height - lp.height) / 2)
        }
    }
}

// MARK: - Inline mentions

/**
 * How the draft is drawn while Composer Autocomplete is on: the active trigger tinted and chosen
 * mentions coloured by kind.
 */
data class AutocompleteTextStyling(
    val text: String,
    val trigger: TextRange?,
    val triggerColor: Color,
    val mentions: List<AnnotatedString.Range<SpanStyle>>,
)

/**
 * Bridges the composer's text field with Composer Autocomplete.
 * - tints the active `@` or `/` trigger (`#9cc0ff` dark, system blue light);
 * - colours chosen mentions by kind ([outputTransformation] / [visualTransformation]);
 * - deletes a mention whole on a single backspace and confirms Return/Tab while the list is
 *   open ([inputTransformation] / [shouldChangeText]);
 * - handles hardware ↑/↓, Escape, Tab and Return ([handleKeyEvent]);
 * - reports the caret ([selectionDidChange] / [notifyCaretAfterEdit]).
 *
 * The text input wires it as described on each member; the session view configures it from the
 * reducer state with [configure].
 */
@Stable
class ComposerAutocompleteTextBridge {
    var isEnabled: Boolean by mutableStateOf(false)
    var isOpen: Boolean by mutableStateOf(false)
    var hasSelectableRow: Boolean by mutableStateOf(false)
    var activeTrigger: AutocompleteTrigger? by mutableStateOf(null)
    var chips: List<ComposerAutocompleteChip> by mutableStateOf(emptyList())
    var caretUTF16Offset: Int? = null

    var onMoveHighlight: ((Int) -> Unit)? = null
    var onConfirmSelection: (() -> Unit)? = null
    var onDismiss: (() -> Unit)? = null
    var onDeleteChip: ((UUID) -> Unit)? = null
    var onCaretChanged: ((Int?) -> Unit)? = null

    /** The latest styling, published by [rememberAutocompleteTextStyling]; read by the transformations. */
    var styling: AutocompleteTextStyling? by mutableStateOf(null)
        internal set

    private var isUpdatingProgrammaticText = false
    private var lastSentCaretOffset: Int? = null

    /** Mirrors the reducer state and routes callbacks to [send]. */
    fun configure(
        state: ComposerAutocompleteState,
        isEnabled: Boolean,
        send: (ComposerAutocompleteAction) -> Unit,
    ) {
        this.isEnabled = isEnabled
        isOpen = state.isOpen
        hasSelectableRow = state.rows.any { it.isSelectable }
        activeTrigger = state.activeTrigger
        chips = state.chips
        caretUTF16Offset = state.caretUTF16Offset
        onMoveHighlight = { send(ComposerAutocompleteAction.MoveHighlight(it)) }
        onConfirmSelection = { send(ComposerAutocompleteAction.ConfirmSelection) }
        onDismiss = { send(ComposerAutocompleteAction.Dismissed) }
        onDeleteChip = { send(ComposerAutocompleteAction.ChipDeleted(it)) }
        onCaretChanged = { send(ComposerAutocompleteAction.CaretChanged(it)) }
    }

    /** Wrap a programmatic text replacement (draft set from the reducer) so it reports no caret. */
    fun beginProgrammaticTextUpdate() {
        isUpdatingProgrammaticText = true
    }

    fun endProgrammaticTextUpdate() {
        isUpdatingProgrammaticText = false
    }

    fun syncLastSentCaretOffset() {
        lastSentCaretOffset = caretUTF16Offset
    }

    /** Call after each user edit. */
    fun notifyCaretAfterEdit(text: String, selection: TextRange, composition: TextRange?) {
        emitCaretIfNeeded(text, selection, composition, requireDiffFromState = true)
    }

    /**
     * Where an edit left the caret, for the edit's own action ([ComposerAutocompleteAction.TextEdited]):
     * what [notifyCaretAfterEdit] would have sent on its own.
     */
    fun caretUpdateAfterEdit(text: String, selection: TextRange, composition: TextRange?): ComposerAutocompleteAction.CaretUpdate {
        if (!isEnabled || isUpdatingProgrammaticText || composition != null) return ComposerAutocompleteAction.CaretUpdate.Unchanged
        val actual = normalizedCaretOffset(selection, text.length)
        if (actual == caretUTF16Offset || actual == lastSentCaretOffset) return ComposerAutocompleteAction.CaretUpdate.Unchanged
        lastSentCaretOffset = actual
        return ComposerAutocompleteAction.CaretUpdate.Moved(actual)
    }

    /** Call when the selection moves. */
    fun selectionDidChange(text: String, selection: TextRange, composition: TextRange?, committedText: String) {
        if (text != committedText) return
        emitCaretIfNeeded(committedText, selection, composition, requireDiffFromState = false)
    }

    private fun emitCaretIfNeeded(text: String, selection: TextRange, composition: TextRange?, requireDiffFromState: Boolean) {
        if (!isEnabled || isUpdatingProgrammaticText || composition != null) return
        val actual = normalizedCaretOffset(selection, text.length)
        if (requireDiffFromState && actual == caretUTF16Offset) return
        if (actual == lastSentCaretOffset) return
        lastSentCaretOffset = actual
        onCaretChanged?.invoke(actual)
    }

    private fun normalizedCaretOffset(selection: TextRange, textLength: Int): Int? {
        if (selection.length > 0) return 0
        return if (selection.start < textLength) selection.start else null
    }

    /**
     * Intercepts Return, Tab and single-character Backspace over inline chips before the field
     * mutates text. [start] and [length] are the replaced UTF-16 range in [text]. Returns false
     * when it handled the edit.
     */
    fun shouldChangeText(text: String, start: Int, length: Int, replacement: String): Boolean {
        if (!isEnabled) return true
        if (isOpen && hasSelectableRow && (replacement == "\n" || replacement == "\r" || replacement == "\t")) {
            onConfirmSelection?.invoke()
            return false
        }
        // Single-character backspace at or inside an inline chip deletes the whole chip at once;
        // wider ranges delete normally and prune chips in `draftChanged`.
        if (replacement.isEmpty() && length == 1) {
            val resolved = AutocompleteTrigger.resolvedChipRanges(text, chips)
            for (entry in resolved) {
                val intersection = min(start + length, entry.end) - max(start, entry.start)
                if (intersection > 0 && !(start == entry.start && length == entry.length)) {
                    onDeleteChip?.invoke(entry.chip.id)
                    return false
                }
            }
        }
        return true
    }

    /**
     * For a value-based `BasicTextField`: whether to accept [new] in place of [old] (single
     * contiguous edits go through [shouldChangeText]).
     */
    fun shouldAcceptValueChange(old: String, new: String): Boolean {
        if (old == new) return true
        var prefix = 0
        val maxPrefix = min(old.length, new.length)
        while (prefix < maxPrefix && old[prefix] == new[prefix]) prefix++
        var suffix = 0
        while (suffix < min(old.length, new.length) - prefix &&
            old[old.length - 1 - suffix] == new[new.length - 1 - suffix]
        ) suffix++
        val replaced = old.length - prefix - suffix
        val replacement = new.substring(prefix, new.length - suffix)
        return shouldChangeText(old, prefix, replaced, replacement)
    }

    /** An [InputTransformation] for a `TextFieldState` field that applies [shouldChangeText]. */
    val inputTransformation: InputTransformation = object : InputTransformation {
        @OptIn(ExperimentalFoundationApi::class)
        override fun TextFieldBuffer.transformInput() {
            if (!isEnabled || changes.changeCount != 1) return
            val range = changes.getRange(0)
            val original = changes.getOriginalRange(0)
            val replacement = asCharSequence().subSequence(range.start, range.end).toString()
            if (!shouldChangeText(originalText.toString(), original.start, original.length, replacement)) {
                revertAllChanges()
            }
        }
    }

    /**
     * Hardware keys while the list is open: ↑/↓ move the highlight, Escape dismisses, Tab and
     * Return choose when a row is selectable. Use from `Modifier.onPreviewKeyEvent`. Returns true
     * when consumed.
     */
    fun handleKeyEvent(event: KeyEvent): Boolean {
        if (!isEnabled || !isOpen) return false
        if (event.isShiftPressed || event.isCtrlPressed || event.isAltPressed || event.isMetaPressed) return false
        val isDown = event.type == KeyEventType.KeyDown
        when (event.key) {
            Key.DirectionUp -> { if (isDown) onMoveHighlight?.invoke(-1); return true }
            Key.DirectionDown -> { if (isDown) onMoveHighlight?.invoke(1); return true }
            Key.Escape -> { if (isDown) onDismiss?.invoke(); return true }
            Key.Tab, Key.Enter, Key.NumPadEnter -> {
                if (!hasSelectableRow) return false
                if (isDown) onConfirmSelection?.invoke()
                return true
            }
            else -> return false
        }
    }

    /** Builds the styling for [text]. */
    fun buildStyling(text: String, colors: OpenCodeColors): AutocompleteTextStyling {
        val triggerColor = if (colors.isDark) Color(156, 192, 255) else Color(0, 122, 255)
        val trigger = activeTrigger?.takeIf { isOpen && it.utf16Start >= 0 && it.utf16End <= text.length && it.utf16End > it.utf16Start }
            ?.let { TextRange(it.utf16Start, it.utf16End) }
        val mentions = mutableListOf<AnnotatedString.Range<SpanStyle>>()
        for (entry in AutocompleteTrigger.resolvedChipRanges(text, chips)) {
            val style = mentionStyle(entry.chip.item.kind, colors) ?: continue
            mentions += AnnotatedString.Range(style, entry.start, entry.end)
        }
        return AutocompleteTextStyling(text, trigger, triggerColor, mentions)
    }

    private fun mentionStyle(kind: AutocompleteItem.Kind, colors: OpenCodeColors): SpanStyle? = when (kind) {
        AutocompleteItem.Kind.Agent -> SpanStyle(color = colors.syntaxType)
        AutocompleteItem.Kind.File -> SpanStyle(color = colors.syntaxNumber)
        AutocompleteItem.Kind.Session -> SpanStyle(color = colors.secondaryText, fontWeight = FontWeight.Medium)
        else -> null
    }

    private inline fun applyStyling(styling: AutocompleteTextStyling, length: Int, addStyle: (SpanStyle, Int, Int) -> Unit) {
        styling.trigger?.let { if (it.end <= length) addStyle(SpanStyle(color = styling.triggerColor), it.start, it.end) }
        for (mention in styling.mentions) addStyle(mention.item, mention.start, mention.end)
    }

    /** For a `TextFieldState` field: tints the trigger and colours mentions. */
    val outputTransformation: OutputTransformation = object : OutputTransformation {
        override fun TextFieldBuffer.transformOutput() {
            val current = styling ?: return
            if (!isEnabled || current.text != asCharSequence().toString()) return
            applyStyling(current, length) { style, s, e -> addStyle(style, s, e) }
        }
    }

    /** For a value-based field: the same styling as a [VisualTransformation] (identity offsets). */
    val visualTransformation: VisualTransformation = VisualTransformation { input ->
        val current = styling
        if (!isEnabled || current == null || current.text != input.text) {
            TransformedText(input, OffsetMapping.Identity)
        } else {
            val builder = AnnotatedString.Builder(input)
            applyStyling(current, input.text.length) { style, s, e -> builder.addStyle(style, s, e) }
            TransformedText(builder.toAnnotatedString(), OffsetMapping.Identity)
        }
    }
}

/**
 * Builds and publishes the draft's styling to [bridge] for its
 * [ComposerAutocompleteTextBridge.outputTransformation] / `visualTransformation`. Call it in the
 * text input with its text.
 */
@Composable
fun rememberAutocompleteTextStyling(bridge: ComposerAutocompleteTextBridge, text: String): AutocompleteTextStyling? {
    val colors = OpenCodeTheme.colors
    val enabled = bridge.isEnabled
    val chips = bridge.chips
    val trigger = bridge.activeTrigger
    val open = bridge.isOpen
    val styling = remember(enabled, text, chips, trigger, open, colors) {
        if (!enabled) null else bridge.buildStyling(text, colors)
    }
    SideEffect {
        if (bridge.styling != styling) bridge.styling = styling
    }
    return styling
}

/** The session view's `syncComposerAutocomplete(state:)`: mirrors [state] into [bridge] and routes its callbacks to [send]. */
@Composable
fun SyncComposerAutocomplete(
    state: ComposerAutocompleteState,
    isEnabled: Boolean,
    bridge: ComposerAutocompleteTextBridge,
    send: (ComposerAutocompleteAction) -> Unit,
) {
    val currentSend by rememberUpdatedState(send)
    SideEffect { bridge.configure(state, isEnabled) { currentSend(it) } }
}
