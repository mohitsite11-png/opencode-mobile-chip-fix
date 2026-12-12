package ai.opencode.feature.system.widgets.home

import ai.opencode.core.R as CoreR
import ai.opencode.core.strings.localized
import ai.opencode.feature.system.R
import ai.opencode.feature.system.SystemAction
import ai.opencode.feature.system.intents.AskOpenCodeActivity
import ai.opencode.feature.system.intents.OpenCodeControlKind
import ai.opencode.feature.system.intents.SystemActionActivity
import ai.opencode.feature.system.widgets.OpenCodeControls
import android.content.Intent
import androidx.compose.runtime.Composable
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.ColorFilter
import androidx.glance.GlanceModifier
import androidx.glance.Image
import androidx.glance.ImageProvider
import androidx.glance.LocalContext
import androidx.glance.LocalSize
import androidx.glance.action.Action
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import androidx.glance.appwidget.SizeMode
import androidx.glance.appwidget.action.actionStartActivity
import androidx.glance.appwidget.cornerRadius
import androidx.glance.background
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
import androidx.glance.semantics.contentDescription
import androidx.glance.semantics.semantics
import androidx.glance.text.Text
import androidx.glance.text.TextAlign
import androidx.glance.text.TextStyle
import androidx.glance.unit.ColorProvider

/**
 * A shortcut for sending a prompt, drawn as the composer at every size: the field and send open Ask OpenCode,
 * the mic starts a call, and each project opens a new session in it.
 */
class AskWidget : HomeWidget() {
    override val sizeMode = SizeMode.Exact

    @Composable
    override fun Content(data: HomeWidgetData) {
        val server = data.current
        val size = LocalSize.current
        val roomy = size.width >= ROOMY_WIDTH
        val wide = size.width >= WIDE_WIDTH
        when {
            server == null && size.height < CHIPS_HEIGHT -> NotPairedRow(wide)
            server == null -> HomeWidgetNotPaired()
            size.height < TWO_ROWS_HEIGHT -> OneRow(mic = roomy, short = !wide)
            wide && size.height >= FULL_HEIGHT -> {
                val projects = if (size.height >= CHIPS_HEIGHT) projects(server) else emptyList()
                Full(data.currentServerKey, projects, size.width)
            }
            wide -> Composer(data.currentServerKey, projects(server).firstOrNull(), emptyList(), short = false)
            else -> {
                val fontScale = LocalContext.current.resources.configuration.fontScale
                val rows = ((size.height.value - COMPOSER_CHROME - COMPOSER_LINE * fontScale) / PROJECT_ROW).toInt()
                Composer(data.currentServerKey, null, projects(server).take(rows), short = !roomy)
            }
        }
    }

    private companion object {
        val ROOMY_WIDTH = 150.dp
        val WIDE_WIDTH = 250.dp
        val TWO_ROWS_HEIGHT = 88.dp
        val FULL_HEIGHT = 144.dp
        val CHIPS_HEIGHT = 186.dp
    }
}

class AskWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget: GlanceAppWidget = AskWidget()
}

/** One session per project, newest first. */
private fun projects(server: HomeWidgetData.Server): List<HomeWidgetData.Session> {
    val seen = mutableSetOf<String>()
    val result = mutableListOf<HomeWidgetData.Session>()
    for (session in server.sessions.sortedByDescending { it.updatedAt }) {
        val id = session.projectID ?: continue
        if (seen.add(id)) result += session
    }
    return result
}

@Composable
private fun askAction(): Action = actionStartActivity(Intent(LocalContext.current, AskOpenCodeActivity::class.java))

@Composable
private fun placeholderStyle(): TextStyle = HomeWidgetText.body(homeWidgetColors.secondaryText).copy(fontSize = 14.sp)

@Composable
private fun Icon(drawable: Int, color: ColorProvider) {
    Image(ImageProvider(drawable), contentDescription = null, modifier = GlanceModifier.size(16.dp), colorFilter = ColorFilter.tint(color))
}

/** A 48 dp tall target around an icon, filled when [fill] is set. */
@Composable
private fun IconButton(drawable: Int, description: String, onClick: Action, width: Dp = 48.dp, fill: Dp? = null) {
    val colors = homeWidgetColors
    Box(
        modifier = GlanceModifier.width(width).height(48.dp).clickable(onClick).semantics { contentDescription = description },
        contentAlignment = Alignment.Center,
    ) {
        if (fill == null) {
            Icon(drawable, colors.secondaryText)
        } else {
            HomeWidgetSurface(GlanceModifier.size(fill), fill = colors.primary, border = colors.primary) { Icon(drawable, colors.onPrimary) }
        }
    }
}

@Composable
private fun MicButton() {
    val call = OpenCodeControls.intent(LocalContext.current, OpenCodeControlKind.START_CALL, null)
    IconButton(CoreR.drawable.ms_mic, localized(R.string.system_start_call), actionStartActivity(call), width = 40.dp)
}

@Composable
private fun SendButton() {
    IconButton(CoreR.drawable.ms_arrow_upward, localized(R.string.system_ask_title), askAction(), fill = 32.dp)
}

/** Too short for two lines: the field's text and its controls on one. */
@Composable
private fun OneRow(mic: Boolean, short: Boolean) {
    val placeholder = if (short) R.string.system_home_widget_ask_placeholder_short else R.string.system_home_widget_ask_placeholder
    HomeWidgetCard(GlanceModifier.clickable(askAction())) {
        Row(
            modifier = GlanceModifier.fillMaxSize().padding(start = if (mic) 16.dp else 12.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(localized(placeholder), GlanceModifier.defaultWeight(), placeholderStyle(), maxLines = 1)
            if (mic) MicButton()
            SendButton()
        }
    }
}

/** The field's text over its controls, as the desktop composer draws them. */
@Composable
private fun FieldContent(
    serverKey: String?,
    project: HomeWidgetData.Session?,
    short: Boolean = false,
    modifier: GlanceModifier = GlanceModifier.fillMaxSize(),
    wordmark: Dp? = null,
) {
    val placeholder = if (short) R.string.system_home_widget_ask_placeholder_short else R.string.system_home_widget_ask_placeholder
    val text = GlanceModifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, top = 11.dp)
    Column(modifier = modifier) {
        Text(localized(placeholder), if (wordmark == null) text.defaultWeight() else text, placeholderStyle(), maxLines = 1)
        if (wordmark != null) {
            Box(modifier = GlanceModifier.fillMaxWidth().defaultWeight(), contentAlignment = Alignment.Center) {
                HomeWidgetWordmark(wordmark)
            }
        }
        Row(modifier = GlanceModifier.fillMaxWidth().padding(end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(modifier = GlanceModifier.defaultWeight().padding(start = 12.dp)) {
                if (project != null) ProjectChip(serverKey, project)
            }
            MicButton()
            SendButton()
        }
    }
}

/** 4x2: the wordmark, the field, and as many of the newest projects as fit. */
@Composable
private fun Full(serverKey: String?, projects: List<HomeWidgetData.Session>, width: Dp) {
    HomeWidgetCard {
        Column(
            modifier = GlanceModifier.fillMaxSize().padding(start = 12.dp, end = 12.dp, top = 13.dp, bottom = 10.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            HomeWidgetWordmark(150.dp)
            Spacer(GlanceModifier.height(12.dp))
            HomeWidgetSurface(
                modifier = GlanceModifier.fillMaxWidth().defaultWeight().clickable(askAction()),
                radius = 10.dp,
                contentAlignment = Alignment.TopStart,
            ) { FieldContent(serverKey, project = null) }
            if (projects.isNotEmpty()) {
                Spacer(GlanceModifier.height(13.dp))
                ChipRow(serverKey, projects, width - 26.dp)
            }
        }
    }
}

/** The card as the field, over a row for each of [rows] when the widget is tall enough for them. */
@Composable
private fun Composer(serverKey: String?, chip: HomeWidgetData.Session?, rows: List<HomeWidgetData.Session>, short: Boolean) {
    val colors = homeWidgetColors
    val size = LocalSize.current
    val spare = size.height.value - rows.size * PROJECT_ROW >= WORDMARK_HEIGHT
    HomeWidgetCard {
        Column(modifier = GlanceModifier.fillMaxSize().padding(bottom = if (rows.isEmpty()) 0.dp else PROJECT_INSET.dp)) {
            FieldContent(
                serverKey,
                chip,
                short,
                GlanceModifier.fillMaxWidth().defaultWeight().clickable(askAction()),
                wordmark = (size.width - 48.dp).takeIf { spare },
            )
            for (session in rows) {
                Column(modifier = GlanceModifier.fillMaxWidth().height(PROJECT_ROW.dp).padding(horizontal = 12.dp)) {
                    Box(modifier = GlanceModifier.fillMaxWidth().height(1.dp).background(colors.border)) {}
                    ProjectRow(serverKey, session, GlanceModifier.fillMaxWidth().defaultWeight())
                }
            }
        }
    }
}

@Composable
private fun ProjectRow(serverKey: String?, session: HomeWidgetData.Session, modifier: GlanceModifier) {
    val name = session.projectName.orEmpty()
    val action = SystemAction(serverKey, SystemAction.Destination.Draft(session.projectID))
    Row(
        modifier = modifier.clickable(actionStartActivity(SystemActionActivity.intent(LocalContext.current, action)))
            .padding(horizontal = 4.dp)
            .semantics { contentDescription = localized(R.string.system_home_widget_ask_new_session_in, name) },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        HomeWidgetProjectBadge(session)
        Spacer(GlanceModifier.width(10.dp))
        Text(name, GlanceModifier.defaultWeight(), HomeWidgetText.body(), maxLines = 1)
    }
}

/** Chips sized to their names; the last one that fits only in part takes the rest of the row and ellipsizes. */
@Composable
private fun ChipRow(serverKey: String?, projects: List<HomeWidgetData.Session>, width: Dp) {
    val fontScale = LocalContext.current.resources.configuration.fontScale
    Row(modifier = GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        var left = width.value
        for ((index, session) in projects.take(5).withIndex()) {
            val gap = if (index == 0) 0f else CHIP_GAP
            val chip = CHIP_INSET + session.projectName.orEmpty().length * CHAR_WIDTH * fontScale
            if (gap + CHIP_INSET + 4 * CHAR_WIDTH * fontScale > left) break
            if (gap > 0) Spacer(GlanceModifier.width(gap.dp))
            if (gap + chip > left) {
                Box(modifier = GlanceModifier.defaultWeight()) { ProjectChip(serverKey, session) }
                break
            }
            ProjectChip(serverKey, session)
            left -= gap + chip
        }
    }
}

@Composable
private fun ProjectChip(serverKey: String?, session: HomeWidgetData.Session) {
    val name = session.projectName.orEmpty()
    val action = SystemAction(serverKey, SystemAction.Destination.Draft(session.projectID))
    Row(
        modifier = GlanceModifier.height(32.dp).cornerRadius(6.dp)
            .clickable(actionStartActivity(SystemActionActivity.intent(LocalContext.current, action)))
            .padding(horizontal = 4.dp)
            .semantics { contentDescription = localized(R.string.system_home_widget_ask_new_session_in, name) },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        HomeWidgetProjectBadge(session, size = 16.dp)
        Spacer(GlanceModifier.width(6.dp))
        Text(name, style = HomeWidgetText.caption(), maxLines = 1)
    }
}

private const val CHIP_INSET = 30f
private const val CHIP_GAP = 12f
private const val CHAR_WIDTH = 6.2f
private const val PROJECT_INSET = 6f
private const val COMPOSER_CHROME = 60f + PROJECT_INSET
private const val COMPOSER_LINE = 20f
private const val PROJECT_ROW = 46f
private const val WORDMARK_HEIGHT = 144f

/** Not paired, too short for [HomeWidgetNotPaired]: the whole widget opens the app to pair. */
@Composable
private fun NotPairedRow(wide: Boolean) {
    val context = LocalContext.current
    val launch = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return HomeWidgetCard {}
    val open = actionStartActivity(launch)
    HomeWidgetCard(GlanceModifier.clickable(open)) {
        if (!wide) {
            Box(modifier = GlanceModifier.fillMaxSize().padding(horizontal = 12.dp), contentAlignment = Alignment.Center) {
                Text(localized(R.string.system_home_widget_pair), style = HomeWidgetText.title().copy(textAlign = TextAlign.Center), maxLines = 2)
            }
            return@HomeWidgetCard
        }
        Column(modifier = GlanceModifier.fillMaxSize().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(localized(R.string.system_home_widget_pair), style = HomeWidgetText.title(), maxLines = 1)
            Text(localized(R.string.system_home_widget_not_paired), style = HomeWidgetText.caption(), maxLines = 1)
        }
    }
}
