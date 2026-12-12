package ai.opencode.feature.system.widgets.home

import ai.opencode.core.sharing.shared
import ai.opencode.core.strings.localized
import ai.opencode.core.ui.AppTheme
import ai.opencode.core.ui.AppearanceColorScheme
import ai.opencode.core.ui.OpenCodeColors
import ai.opencode.core.ui.ThemeSharedKeys
import ai.opencode.feature.system.R
import android.content.Context
import androidx.annotation.DrawableRes
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.ColorFilter
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.GlanceTheme
import androidx.glance.Image
import androidx.glance.ImageProvider
import androidx.glance.LocalContext
import androidx.glance.LocalSize
import androidx.glance.action.Action
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.action.actionStartActivity
import androidx.glance.appwidget.appWidgetBackground
import androidx.glance.appwidget.cornerRadius
import androidx.glance.appwidget.provideContent
import androidx.glance.background
import androidx.glance.color.ColorProvider
import androidx.glance.layout.Alignment
import androidx.glance.layout.Box
import androidx.glance.layout.Column
import androidx.glance.layout.Row
import androidx.glance.layout.Spacer
import androidx.glance.layout.fillMaxSize
import androidx.glance.layout.fillMaxWidth
import androidx.glance.layout.height
import androidx.glance.layout.padding
import androidx.glance.layout.size
import androidx.glance.layout.width
import androidx.glance.text.FontFamily
import androidx.glance.text.FontWeight
import androidx.glance.text.Text
import androidx.glance.text.TextStyle
import androidx.glance.unit.ColorProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** A home-screen widget that draws [HomeWidgetData] in the app's theme and redraws when the data changes. */
abstract class HomeWidget : GlanceAppWidget() {
    override suspend fun provideGlance(context: Context, id: GlanceId) {
        withContext(Dispatchers.IO) { HomeWidgetStore.load(context) }
        provideContent {
            val data = HomeWidgetStore.data.collectAsState().value ?: HomeWidgetData()
            HomeWidgetTheme { Content(data) }
        }
    }

    @Composable
    protected abstract fun Content(data: HomeWidgetData)
}

/** The app theme's colours for a widget, each in light and dark. */
class HomeWidgetColors(
    val canvas: ColorProvider,
    /** A raised control on the canvas, such as a button or field. */
    val card: ColorProvider,
    val code: ColorProvider,
    val border: ColorProvider,
    /** The hairline around a field or button, a step stronger than [border] in dark. */
    val surfaceBorder: ColorProvider,
    val text: ColorProvider,
    val secondaryText: ColorProvider,
    val tertiaryText: ColorProvider,
    /** The one filled button. */
    val primary: ColorProvider,
    val onPrimary: ColorProvider,
    val accent: ColorProvider,
    /** Warning text. */
    val warning: ColorProvider,
    /** The dot on what needs an answer. */
    val attention: ColorProvider,
    /** The unread dot. */
    val signal: ColorProvider,
    val danger: ColorProvider,
)

private val LocalHomeWidgetColors = staticCompositionLocalOf<HomeWidgetColors> { error("HomeWidgetTheme is missing") }

val homeWidgetColors: HomeWidgetColors
    @Composable get() = LocalHomeWidgetColors.current

@Composable
fun HomeWidgetTheme(content: @Composable () -> Unit) {
    val theme = shared(ThemeSharedKeys.appTheme).value
    val scheme = shared(ThemeSharedKeys.appearanceColorScheme).value
    val light = OpenCodeColors.resolve(theme, isDark = scheme == AppearanceColorScheme.Dark)
    val dark = OpenCodeColors.resolve(theme, isDark = scheme != AppearanceColorScheme.Light)
    fun pair(pick: (OpenCodeColors) -> Color): ColorProvider = ColorProvider(day = pick(light), night = pick(dark))
    val material = GlanceTheme.colors
    val brand = theme == AppTheme.OpenCode
    val warning = ColorProvider(day = Color(0xFF8E7231), night = Color(0xFFF2CF76))
    val attention = ColorProvider(day = Color(0xFFE7AF36), night = Color(0xFFF2CF76))
    val colors = if (theme == AppTheme.System) {
        HomeWidgetColors(
            canvas = material.widgetBackground,
            card = material.surfaceVariant,
            code = material.surfaceVariant,
            border = material.outline,
            surfaceBorder = material.outline,
            text = material.onSurface,
            secondaryText = material.onSurfaceVariant,
            tertiaryText = material.outline,
            primary = material.primary,
            onPrimary = material.onPrimary,
            accent = material.primary,
            warning = warning,
            attention = attention,
            signal = material.primary,
            danger = pair { it.danger },
        )
    } else {
        HomeWidgetColors(
            canvas = pair { it.canvas },
            card = pair { if (brand && it.isDark) Color(0xFF242424) else it.groupedCard },
            code = pair { it.codeBand },
            border = pair { it.border },
            surfaceBorder = pair { if (it.isDark) it.inlineCodeFill else it.border },
            text = pair { it.text },
            secondaryText = pair { it.secondaryText },
            tertiaryText = pair { it.tertiaryText },
            primary = pair { if (brand && it.isDark) it.strongText else it.sendButtonBackground },
            onPrimary = pair { it.sendButtonForeground },
            accent = pair { it.accent },
            warning = warning,
            attention = attention,
            signal = pair { it.signal },
            danger = pair { it.danger },
        )
    }
    CompositionLocalProvider(LocalHomeWidgetColors provides colors, content = content)
}

/** The desktop type scale in the system font, since Glance can't draw Inter or OpenMono. */
object HomeWidgetText {
    @Composable
    fun title(color: ColorProvider = homeWidgetColors.text): TextStyle = TextStyle(color = color, fontSize = 14.sp, fontWeight = FontWeight.Medium)

    @Composable
    fun body(color: ColorProvider = homeWidgetColors.text): TextStyle = TextStyle(color = color, fontSize = 13.sp)

    @Composable
    fun caption(color: ColorProvider = homeWidgetColors.secondaryText): TextStyle = TextStyle(color = color, fontSize = 12.sp)

    @Composable
    fun code(color: ColorProvider = homeWidgetColors.text): TextStyle =
        TextStyle(color = color, fontSize = 12.sp, fontFamily = FontFamily.Monospace)
}

/** The widget's own surface: the canvas with a hairline, on the launcher's corner radius. */
@Composable
fun HomeWidgetCard(modifier: GlanceModifier = GlanceModifier, content: @Composable () -> Unit) {
    val colors = homeWidgetColors
    Box(
        modifier = modifier.fillMaxSize()
            .appWidgetBackground()
            .background(colors.border)
            .cornerRadius(android.R.dimen.system_app_widget_background_radius)
            .padding(1.dp),
    ) {
        Box(
            modifier = GlanceModifier.fillMaxSize()
                .background(colors.canvas)
                .cornerRadius(android.R.dimen.system_app_widget_background_radius),
            content = content,
        )
    }
}

/** A flat fill with a hairline, for a button, field or chip. */
@Composable
fun HomeWidgetSurface(
    modifier: GlanceModifier = GlanceModifier,
    fill: ColorProvider = homeWidgetColors.card,
    border: ColorProvider = homeWidgetColors.surfaceBorder,
    radius: Dp = 8.dp,
    contentAlignment: Alignment = Alignment.Center,
    content: @Composable () -> Unit,
) {
    Box(modifier = modifier.background(border).cornerRadius(radius).padding(1.dp)) {
        Box(
            modifier = GlanceModifier.fillMaxSize().background(fill).cornerRadius(radius - 1.dp),
            contentAlignment = contentAlignment,
            content = content,
        )
    }
}

/** The mark, a title and a short status line after an optional [detailIcon], with room for trailing controls. */
@Composable
fun HomeWidgetHeader(
    title: String,
    modifier: GlanceModifier = GlanceModifier,
    detail: String? = null,
    detailColor: ColorProvider = homeWidgetColors.secondaryText,
    @DrawableRes detailIcon: Int? = null,
    trailing: @Composable () -> Unit = {},
) {
    Row(modifier = modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Image(
            provider = ImageProvider(R.drawable.ic_opencode_mark),
            contentDescription = null,
            modifier = GlanceModifier.size(16.dp),
            colorFilter = ColorFilter.tint(homeWidgetColors.text),
        )
        Spacer(GlanceModifier.width(8.dp))
        Text(title, style = HomeWidgetText.title().copy(fontWeight = FontWeight.Bold), maxLines = 1)
        Spacer(GlanceModifier.width(8.dp))
        if (detailIcon != null) {
            Image(
                provider = ImageProvider(detailIcon),
                contentDescription = null,
                modifier = GlanceModifier.size(12.dp),
                colorFilter = ColorFilter.tint(detailColor),
            )
            Spacer(GlanceModifier.width(4.dp))
        }
        Text(detail.orEmpty(), modifier = GlanceModifier.defaultWeight(), style = HomeWidgetText.caption(detailColor), maxLines = 1)
        trailing()
    }
}

/** A project's letter on its colour. */
@Composable
fun HomeWidgetProjectBadge(initial: String?, fill: Int?, size: Dp = 20.dp) {
    Box(modifier = GlanceModifier.size(size).background(Color(fill ?: DEFAULT_BADGE)).cornerRadius(5.dp), contentAlignment = Alignment.Center) {
        Text(initial.orEmpty(), style = TextStyle(color = ColorProvider(Color.White), fontSize = 11.sp, fontWeight = FontWeight.Bold), maxLines = 1)
    }
}

@Composable
fun HomeWidgetProjectBadge(session: HomeWidgetData.Session, size: Dp = 20.dp) {
    HomeWidgetProjectBadge(session.projectInitial, session.badge, size)
}

@Composable
fun HomeWidgetDot(color: ColorProvider, size: Dp = 8.dp) {
    Box(modifier = GlanceModifier.size(size).background(color).cornerRadius(size / 2)) {}
}

/** A text button; [primary] is the one filled button a widget has. */
@Composable
fun HomeWidgetButton(text: String, onClick: Action, modifier: GlanceModifier = GlanceModifier, primary: Boolean = false) {
    val colors = homeWidgetColors
    HomeWidgetSurface(
        modifier = modifier.height(40.dp).clickable(onClick),
        fill = if (primary) colors.primary else colors.card,
        border = if (primary) colors.primary else colors.surfaceBorder,
    ) {
        Text(
            text,
            modifier = GlanceModifier.padding(horizontal = 12.dp),
            style = HomeWidgetText.body(if (primary) colors.onPrimary else colors.text).copy(fontWeight = FontWeight.Medium),
            maxLines = 1,
        )
    }
}

/** A command or path, in the monospaced font on the code fill, after an optional [label] such as the tool's name. */
@Composable
fun HomeWidgetCode(text: String, modifier: GlanceModifier = GlanceModifier, maxLines: Int = 2, label: String? = null) {
    Box(modifier = modifier.fillMaxWidth().background(homeWidgetColors.border).cornerRadius(6.dp).padding(1.dp)) {
        Row(GlanceModifier.fillMaxWidth().background(homeWidgetColors.code).cornerRadius(5.dp).padding(horizontal = 8.dp, vertical = 10.dp)) {
            if (label != null) {
                Text(label, style = HomeWidgetText.caption(homeWidgetColors.text).copy(fontWeight = FontWeight.Medium), maxLines = 1)
                Spacer(GlanceModifier.width(8.dp))
            }
            Text(text, style = HomeWidgetText.code(homeWidgetColors.secondaryText), maxLines = maxLines)
        }
    }
}

/** The pixel wordmark, muted. */
@Composable
fun HomeWidgetWordmark(width: Dp = 156.dp) {
    Image(
        provider = ImageProvider(R.drawable.ic_opencode_wordmark),
        contentDescription = null,
        modifier = GlanceModifier.size(width, width * 7 / 39),
        colorFilter = ColorFilter.tint(ColorProvider(day = Color(0xFFD2D2D2), night = Color(0xFF4E4E4E))),
    )
}

/** The ring before "Working". It stands still: nothing spins on a home screen. */
@Composable
fun HomeWidgetWorking(size: Dp = 12.dp) {
    Image(
        provider = ImageProvider(R.drawable.ic_home_widget_working),
        contentDescription = null,
        modifier = GlanceModifier.size(size),
        colorFilter = ColorFilter.tint(homeWidgetColors.secondaryText),
    )
}

/** What a widget shows before the app has ever listed a server's sessions. */
@Composable
fun HomeWidgetNotPaired() {
    val context = LocalContext.current
    val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
    HomeWidgetCard {
        Column(
            modifier = GlanceModifier.fillMaxSize().padding(16.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            val size = LocalSize.current
            if (size.width >= 200.dp && size.height >= 150.dp) {
                HomeWidgetWordmark()
                Spacer(GlanceModifier.height(18.dp))
            }
            Text(localized(R.string.system_home_widget_not_paired), style = HomeWidgetText.title(), maxLines = 2)
            if (launch != null) {
                Spacer(GlanceModifier.height(14.dp))
                // A button without a width stretches to the widget's.
                HomeWidgetButton(
                    localized(R.string.system_home_widget_pair),
                    actionStartActivity(launch),
                    modifier = GlanceModifier.width(minOf(136.dp, size.width - 32.dp)),
                    primary = true,
                )
            }
        }
    }
}

private const val DEFAULT_BADGE = 0xFF5C5C5C.toInt()
