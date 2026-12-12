package ai.opencode.feature.settings.onboarding

import ai.opencode.core.motion.motionPress
import ai.opencode.core.ui.OpenCodeFonts
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeShape
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.openCodeTapTarget
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.material3.ripple
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.LineBreak
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import kotlin.math.min
import kotlin.math.roundToInt

/** The onboarding's own type, in sp so font scaling applies. */
internal object ResonanceText {
    private fun style(
        size: Float,
        lineHeight: Float? = null,
        weight: FontWeight = FontWeight.Normal,
        tracking: Float = 0f,
        mono: Boolean = false,
    ) = TextStyle(
        fontFamily = if (mono) OpenCodeFonts.monospace else OpenCodeFonts.system,
        fontWeight = weight,
        fontSize = size.sp,
        lineHeight = lineHeight?.sp ?: TextUnit.Unspecified,
        letterSpacing = if (tracking == 0f) TextUnit.Unspecified else tracking.sp,
    )

    val title = style(25f, 31f, FontWeight.SemiBold, -0.72f).copy(lineBreak = LineBreak.Heading)
    val navTitle = style(16f, 22f, FontWeight.SemiBold)
    val body = style(15f, 22f)
    val sub = style(15f, 21f).copy(lineBreak = LineBreak.Heading)
    val host = style(12.5f, 18f, FontWeight.Medium, mono = true)
    val stepNumber = style(11.5f, 22f, FontWeight.Medium, mono = true)
    val command = style(12.5f, 18f, FontWeight.Medium, mono = true)
    val segment = style(13f, 18f, FontWeight.Medium)
    val cta = style(16f, 22f, FontWeight.SemiBold)
    val quiet = style(14.5f, 20f, FontWeight.Medium)
    val pill = style(15f, 20f, FontWeight.Medium)
    val sheetButton = style(16f, 22f)
    val groupHead = style(12.5f, 17f, FontWeight.Medium, 0.125f)
    val groupHint = style(12.5f, 17.5f)
    val field = style(15f, 20f)
    val fieldMono = style(13.5f, 20f, mono = true)
    val pasteButton = style(13f, 18f, FontWeight.Medium)
}

/**
 * [text] with `**strong**` runs in [strong] and `` `code` `` runs in the monospace face. The
 * markers come from the string resources, so translations keep them.
 */
internal fun resonanceRichText(text: String, strong: SpanStyle, code: SpanStyle): AnnotatedString = buildAnnotatedString {
    var i = 0
    while (i < text.length) {
        if (text.startsWith("**", i)) {
            val end = text.indexOf("**", i + 2)
            if (end > i) {
                withStyle(strong) { append(text.substring(i + 2, end)) }
                i = end + 2
                continue
            }
        }
        if (text[i] == '`') {
            val end = text.indexOf('`', i + 1)
            if (end > i) {
                withStyle(code) { append(text.substring(i + 1, end)) }
                i = end + 1
                continue
            }
        }
        append(text[i])
        i += 1
    }
}

internal fun codeSpan(color: Color): SpanStyle = SpanStyle(fontFamily = OpenCodeFonts.monospace, color = color, fontSize = 0.9.em)

/** A page's words: the title, an optional line under it, and the server's address in mono. */
@Composable
internal fun ResonanceMessage(
    title: String,
    palette: ResonancePalette,
    modifier: Modifier = Modifier,
    subtitle: String? = null,
    subtitleIsProblem: Boolean = false,
    host: String? = null,
) {
    Column(modifier.fillMaxWidth().padding(horizontal = 32.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Text(
            title,
            style = ResonanceText.title,
            color = palette.fg,
            textAlign = TextAlign.Center,
            modifier = Modifier.semantics { heading() },
        )
        if (subtitle != null) {
            val color = if (subtitleIsProblem) palette.problem else palette.fg2
            val rich = remember(subtitle, color) {
                resonanceRichText(subtitle, SpanStyle(fontWeight = FontWeight.SemiBold), codeSpan(color))
            }
            Text(
                rich,
                style = ResonanceText.sub,
                color = color,
                textAlign = TextAlign.Center,
                modifier = Modifier.padding(top = 8.dp),
            )
        }
        if (host != null) {
            Text(
                host,
                style = ResonanceText.host,
                color = palette.fg3,
                textAlign = TextAlign.Center,
                modifier = Modifier.padding(top = 9.dp),
            )
        }
    }
}

/** The page's main action: the palette's call-to-action fill. */
@Composable
internal fun ResonancePrimaryButton(
    text: String,
    palette: ResonancePalette,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    symbol: SFSymbol? = null,
    enabled: Boolean = true,
) {
    val interaction = remember { MutableInteractionSource() }
    Row(
        modifier
            .fillMaxWidth()
            .heightIn(min = 50.dp)
            .motionPress(interaction)
            .graphicsLayer { alpha = if (enabled) 1f else 0.4f }
            .clip(OpenCodeShape.control)
            .background(palette.ctaBackground)
            .clickable(interactionSource = interaction, indication = ripple(color = palette.ctaForeground), enabled = enabled, role = Role.Button, onClick = onClick)
            .padding(horizontal = 16.dp, vertical = 12.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (symbol != null) OpenCodeIcon(symbol, contentDescription = null, size = 18.dp, tint = palette.ctaForeground)
        Text(text, style = ResonanceText.cta, color = palette.ctaForeground, textAlign = TextAlign.Center)
    }
}

/** A secondary action: words only, full width. */
@Composable
internal fun ResonanceQuietButton(text: String, palette: ResonancePalette, onClick: () -> Unit, modifier: Modifier = Modifier) {
    val interaction = remember { MutableInteractionSource() }
    Box(
        modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .clip(OpenCodeShape.control)
            .clickable(interactionSource = interaction, indication = ripple(color = palette.fg), role = Role.Button, onClick = onClick)
            .openCodeTapTarget()
            .padding(horizontal = 16.dp, vertical = 10.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(text, style = ResonanceText.quiet, color = palette.fg2, textAlign = TextAlign.Center)
    }
}

/** A small floating control (Cancel at the top, Paste Link over the camera). */
@Composable
internal fun ResonancePillButton(
    text: String,
    palette: ResonancePalette,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    symbol: SFSymbol? = null,
) {
    val interaction = remember { MutableInteractionSource() }
    Box(
        modifier
            .clickable(interactionSource = interaction, indication = null, role = Role.Button, onClick = onClick)
            .openCodeTapTarget(),
        contentAlignment = Alignment.Center,
    ) {
        Row(
            Modifier
                .motionPress(interaction)
                .heightIn(min = if (symbol != null) 40.dp else 34.dp)
                .clip(OpenCodeShape.control)
                .background(palette.glass)
                .border(1.dp, palette.hair, OpenCodeShape.control)
                .padding(start = if (symbol != null) 13.dp else 14.dp, end = if (symbol != null) 16.dp else 14.dp, top = 6.dp, bottom = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(7.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (symbol != null) OpenCodeIcon(symbol, contentDescription = null, size = 16.dp, tint = palette.fg)
            Text(text, style = ResonanceText.pill, color = palette.fg)
        }
    }
}

/** The page's actions, stacked at the bottom. */
@Composable
internal fun ResonanceActions(modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    Column(
        modifier.fillMaxWidth().padding(horizontal = 24.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        content = content,
    )
}

/**
 * A page at the design's places: [top] at the top edge, [body] with its top at [bodyTop] (or,
 * when null, just above the actions, reporting where it landed through [onBodyTop]), and
 * [actions] at the bottom. Reports [onOverflow] when the words would run into the actions or
 * the mark; the caller then switches to [ResonanceFlowPage].
 */
@Composable
internal fun ResonancePinnedPage(
    geometry: ResonanceGeometry,
    bottomPadding: Dp,
    bodyTop: Float?,
    onOverflow: () -> Unit,
    modifier: Modifier = Modifier,
    onBodyTop: (Float) -> Unit = {},
    bodyGap: Dp = 0.dp,
    top: @Composable () -> Unit = {},
    actions: @Composable () -> Unit = {},
    body: @Composable () -> Unit,
) {
    Layout(contents = listOf(top, body, actions), modifier = modifier.fillMaxSize()) { (topM, bodyM, actionsM), constraints ->
        val width = constraints.maxWidth
        val height = constraints.maxHeight
        val loose = Constraints(maxWidth = width)
        val topP = topM.map { it.measure(loose) }
        val actionsP = actionsM.map { it.measure(loose) }
        val bodyP = bodyM.map { it.measure(loose) }
        val actionsHeight = actionsP.sumOf { it.height }
        val bodyHeight = bodyP.sumOf { it.height }
        val actionsY = height - bottomPadding.roundToPx() - actionsHeight
        val topY = (geometry.top * density).roundToInt()
        val bodyY = if (bodyTop != null) {
            (bodyTop * density).roundToInt()
        } else {
            actionsY - bodyGap.roundToPx() - bodyHeight
        }
        val topBottom = topY + (topP.maxOfOrNull { it.height } ?: 0)
        val markRoom = ((geometry.top + ResonanceGeometry.ACCESSIBLE_BAND) * density).roundToInt()
        val overflows = bodyY + bodyHeight > actionsY - 8.dp.roundToPx() ||
            bodyY < topBottom ||
            (bodyTop == null && bodyY < markRoom)
        if (overflows) onOverflow()
        if (bodyTop == null) onBodyTop(bodyY / density)
        layout(width, height) {
            for (p in topP) p.place(0, topY)
            var y = bodyY
            for (p in bodyP) {
                p.place(0, y)
                y += p.height
            }
            y = actionsY
            for (p in actionsP) {
                p.place(0, y)
                y += p.height
            }
        }
    }
}

/**
 * The page under large font scales and on short screens: [top] in the band the mark keeps,
 * then the words and the actions scrolling together under it, the actions at the bottom when
 * everything fits.
 */
@Composable
internal fun ResonanceFlowPage(
    geometry: ResonanceGeometry,
    bottomPadding: Dp,
    reservesMark: Boolean,
    modifier: Modifier = Modifier,
    top: @Composable RowScope.() -> Unit = {},
    actions: @Composable ColumnScope.() -> Unit = {},
    content: @Composable ColumnScope.() -> Unit,
) {
    Column(modifier.fillMaxSize()) {
        Row(
            Modifier
                .fillMaxWidth()
                .padding(top = geometry.top.dp)
                .heightIn(min = if (reservesMark) (ResonanceGeometry.ACCESSIBLE_BAND - 12f).dp else 0.dp)
                .padding(horizontal = 16.dp),
            verticalAlignment = Alignment.Top,
            content = top,
        )
        Spacer(Modifier.padding(top = 12.dp))
        val scroll = rememberScrollState()
        BoxWithConstraints(Modifier.weight(1f).fillMaxWidth().resonanceScrollFade(scroll)) {
            val viewport = maxHeight
            Column(
                Modifier
                    .fillMaxWidth()
                    .verticalScroll(scroll)
                    .heightIn(min = viewport),
                verticalArrangement = Arrangement.SpaceBetween,
            ) {
                Column(Modifier.fillMaxWidth().padding(vertical = 8.dp), horizontalAlignment = Alignment.CenterHorizontally, content = content)
                ResonanceActions(Modifier.padding(top = 16.dp, bottom = bottomPadding), content = actions)
            }
        }
    }
}

/** Fades scrolled content out under the mark's band instead of cutting it. */
private fun Modifier.resonanceScrollFade(scroll: ScrollState): Modifier =
    graphicsLayer { compositingStrategy = CompositingStrategy.Offscreen }.drawWithContent {
        drawContent()
        val fade = min(scroll.value.toFloat(), 24.dp.toPx())
        if (fade > 0f) {
            drawRect(
                Brush.verticalGradient(listOf(Color.Transparent, Color.Black), startY = 0f, endY = fade),
                size = Size(size.width, fade),
                blendMode = BlendMode.DstIn,
            )
        }
    }

/** Keeps a page's content to a readable width, centred. */
@Composable
internal fun ResonanceColumnWidth(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    Box(modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        Box(Modifier.widthIn(max = ResonanceLayout.maxContentWidth).fillMaxSize()) { content() }
    }
}

internal object ResonanceLayout {
    val maxContentWidth = 480.dp

    /** Font scales from here flow the pages. */
    const val FLOWING_FONT_SCALE = 1.3f

    /** Shorter windows (a phone in landscape) flow the pages. */
    const val FLOWING_HEIGHT = 560f
}


/**
 * A bar with a leading control and a title. The title centres on the bar while it fits beside the
 * control on both sides, and otherwise starts after the control and wraps.
 */
@Composable
internal fun ResonanceNavBar(
    modifier: Modifier = Modifier,
    leading: @Composable () -> Unit,
    title: @Composable () -> Unit,
) {
    Layout(contents = listOf(leading, title), modifier = modifier) { (leadingMeasurables, titleMeasurables), constraints ->
        val width = constraints.maxWidth
        val gap = 8.dp.roundToPx()
        val loose = constraints.copy(minWidth = 0, minHeight = 0)
        val leadingPlaceable = leadingMeasurables.firstOrNull()?.measure(loose)
        val leadingWidth = leadingPlaceable?.width ?: 0
        val titleMeasurable = titleMeasurables.firstOrNull()
        val centredRoom = width - 2 * (leadingWidth + gap)
        val centred = titleMeasurable != null && centredRoom > 0 && titleMeasurable.maxIntrinsicWidth(Constraints.Infinity) <= centredRoom
        val titleRoom = if (centred) centredRoom else (width - leadingWidth - gap).coerceAtLeast(0)
        val titlePlaceable = titleMeasurable?.measure(loose.copy(maxWidth = titleRoom))
        val height = maxOf(leadingPlaceable?.height ?: 0, titlePlaceable?.height ?: 0, constraints.minHeight)
        layout(width, height) {
            leadingPlaceable?.placeRelative(0, (height - leadingPlaceable.height) / 2)
            if (titlePlaceable != null) {
                val x = if (centred) (width - titlePlaceable.width) / 2 else leadingWidth + gap
                titlePlaceable.placeRelative(x, (height - titlePlaceable.height) / 2)
            }
        }
    }
}
