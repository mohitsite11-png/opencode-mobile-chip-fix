package ai.opencode.feature.system.widgets.home

import ai.opencode.core.R as CoreR
import ai.opencode.core.strings.localized
import ai.opencode.core.strings.localizedPlural
import ai.opencode.feature.system.R
import ai.opencode.feature.system.ScopedID
import ai.opencode.feature.system.intents.OpenCodeControlKind
import ai.opencode.feature.system.widgets.OpenCodeControls
import ai.opencode.feature.system.widgets.home.HomeWidgetData.Session
import ai.opencode.feature.system.widgets.home.HomeWidgetData.Status
import android.appwidget.AppWidgetManager
import android.content.Context
import android.text.format.DateUtils
import androidx.compose.runtime.Composable
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.glance.ColorFilter
import androidx.glance.GlanceId
import androidx.glance.GlanceModifier
import androidx.glance.Image
import androidx.glance.ImageProvider
import androidx.glance.LocalContext
import androidx.glance.LocalSize
import androidx.glance.action.Action
import androidx.glance.action.ActionParameters
import androidx.glance.action.clickable
import androidx.glance.appwidget.GlanceAppWidget
import androidx.glance.appwidget.GlanceAppWidgetReceiver
import androidx.glance.appwidget.SizeMode
import androidx.glance.appwidget.action.ActionCallback
import androidx.glance.appwidget.action.actionRunCallback
import androidx.glance.appwidget.action.actionStartActivity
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
import androidx.glance.text.FontWeight
import androidx.glance.text.Text

private val NARROW = 170.dp
private val WIDE = 220.dp
private val TIME_WIDTH = 280.dp
private val TALL = 240.dp
private val HEADER_HEIGHT = 44.dp
private val ROW_MIN = 48.dp
private val ROW_MAX = 60.dp
private val MORE_HEIGHT = 24.dp
private const val MAXIMUM_ROWS = 10
private const val MAXIMUM_EXTRA_ROWS = 8

/** The current server's sessions, needs you first, each row opening its session. */
class SessionsWidget : HomeWidget() {
    override val sizeMode: SizeMode = SizeMode.Exact

    @Composable
    override fun Content(data: HomeWidgetData) {
        val key = data.currentServerKey
        val server = data.current
        if (key == null || server == null) return HomeWidgetNotPaired()
        val size = LocalSize.current
        val sessions = server.listed
        val now = System.currentTimeMillis()
        HomeWidgetCard {
            if (size.width < NARROW || (size.width < WIDE && size.height < TALL)) {
                Compact(key, server, sessions, now, size.height)
            } else {
                Column(GlanceModifier.fillMaxSize().padding(top = 4.dp, bottom = 8.dp)) {
                    Header(server, sessions, now, size.width)
                    if (sessions.isEmpty()) {
                        Empty()
                    } else {
                        Rows(key, server, sessions, now, size)
                    }
                }
            }
        }
    }

    companion object {
        /** A session reads as working for this long after the app or a push last saw it so. */
        const val WORKING_FRESH_MILLIS = 2 * 60_000L
    }
}

class SessionsWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget: GlanceAppWidget = SessionsWidget()

    override fun onEnabled(context: Context) {
        super.onEnabled(context)
        SessionsRefresh.schedule(context)
    }

    override fun onDisabled(context: Context) {
        super.onDisabled(context)
        SessionsRefresh.cancel(context)
    }

    override fun onUpdate(context: Context, appWidgetManager: AppWidgetManager, appWidgetIds: IntArray) {
        super.onUpdate(context, appWidgetManager, appWidgetIds)
        SessionsRefresh.redrawWhenWorkingGoesStale(context)
    }
}

class SessionsRefreshAction : ActionCallback {
    override suspend fun onAction(context: Context, glanceId: GlanceId, parameters: ActionParameters) {
        SessionsRefresh.now(context)
    }
}

/** Only whole rows, sharing the height, then a count of the rest. */
@Composable
private fun Rows(key: String, server: HomeWidgetData.Server, sessions: List<Session>, now: Long, size: DpSize) {
    val context = LocalContext.current
    // The card's border and the column's top and bottom padding take 14dp.
    val room = size.height - HEADER_HEIGHT - 14.dp
    var count = rowsFitting(room).coerceAtMost(minOf(sessions.size, MAXIMUM_ROWS))
    var roomForRows = room
    if (count < sessions.size) {
        roomForRows = room - MORE_HEIGHT
        count = rowsFitting(roomForRows).coerceAtMost(MAXIMUM_ROWS)
    }
    count = count.coerceAtLeast(1)
    val rowHeight = ((roomForRows - 1.dp * (count - 1)) / count).coerceIn(ROW_MIN, ROW_MAX)
    Column(GlanceModifier.fillMaxWidth().padding(horizontal = 12.dp)) {
        for (index in 0 until count) {
            SessionRow(key, server, sessions[index], now, divider = index > 0, showTime = size.width >= TIME_WIDTH, height = rowHeight)
        }
    }
    val more = sessions.size - count
    val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
    if (more > 0 && launch != null) {
        Text(
            localizedPlural(R.plurals.system_home_widget_sessions_more, more, more),
            modifier = GlanceModifier.fillMaxWidth().height(MORE_HEIGHT).padding(start = 13.dp, top = 6.dp).clickable(actionStartActivity(launch)),
            style = HomeWidgetText.caption(homeWidgetColors.tertiaryText),
            maxLines = 1,
        )
    }
}

/** How many rows of at least [ROW_MIN], with hairlines between them, fit in [room]. */
private fun rowsFitting(room: Dp): Int = ((room + 1.dp) / (ROW_MIN + 1.dp)).toInt()

/** The 2x2 layout: the top session, with what needs you and what's working counted around it. */
@Composable
private fun Compact(key: String, server: HomeWidgetData.Server, sessions: List<Session>, now: Long, height: Dp) {
    val context = LocalContext.current
    val colors = homeWidgetColors
    val top = sessions.firstOrNull()
    val open = if (top == null) newSession(context) else openSession(context, key, top.id)
    val scale = context.resources.configuration.fontScale
    val titleLine = 21.dp * scale
    val captionLine = 16.dp * scale
    // Room left after the padding, the mark row with its gap (58dp) and one title line, spent on detail in order of importance.
    var room = height - 58.dp - titleLine
    val showStatus = room >= 4.dp + captionLine
    if (showStatus) room -= 4.dp + captionLine
    var badge = 0.dp
    if (room >= 26.dp) {
        badge = 20.dp
        room -= 26.dp
    }
    val showFooter = room >= 8.dp + captionLine
    if (showFooter) room -= 8.dp + captionLine
    val twoLines = room >= titleLine
    if (twoLines) room -= titleLine
    if (badge > 0.dp && room >= 8.dp) {
        badge = 28.dp
        room -= 8.dp
    }
    // On a tall narrow widget, whole one-line rows for the next sessions fill the rest.
    val extraRow = 1.dp + 26.dp * scale
    var extra = 0
    if (top != null && showStatus && showFooter && twoLines) {
        extra = ((room - 16.dp) / extraRow).toInt().coerceIn(0, minOf(sessions.size - 1, MAXIMUM_EXTRA_ROWS))
    }
    if (extra > 0) room -= 10.dp + extraRow * extra
    Column(GlanceModifier.fillMaxSize().clickable(open).padding(start = 13.dp, top = 17.dp, end = 13.dp, bottom = 13.dp)) {
        Row(GlanceModifier.fillMaxWidth().height(20.dp), verticalAlignment = Alignment.CenterVertically) {
            Mark()
            Spacer(GlanceModifier.defaultWeight())
            val waiting = sessions.count { it.status == Status.NeedsInput }
            if (server.refreshFailedAt != 0L) {
                Text(localized(R.string.system_home_widget_sessions_offline_short), style = HomeWidgetText.caption(colors.warning), maxLines = 1)
            } else if (waiting > 0) {
                HomeWidgetDot(colors.attention, size = 7.dp)
                Spacer(GlanceModifier.width(6.dp))
                Text(waiting.toString(), style = HomeWidgetText.caption(colors.text).copy(fontWeight = FontWeight.Medium), maxLines = 1)
            }
        }
        Spacer(GlanceModifier.height(if (room >= 6.dp) 14.dp else 8.dp))
        if (top == null) {
            Text(localized(R.string.system_home_widget_sessions_empty), style = HomeWidgetText.body(colors.secondaryText), maxLines = 2)
            return@Column
        }
        if (badge > 0.dp) {
            HomeWidgetProjectBadge(top, size = badge)
            Spacer(GlanceModifier.height(6.dp))
        }
        Text(top.title, style = HomeWidgetText.title().copy(fontSize = 16.sp), maxLines = if (twoLines) 2 else 1)
        if (showStatus) {
            Spacer(GlanceModifier.height(4.dp))
            StatusLine(server, top, now, detail = false)
        }
        if (extra > 0) {
            Column(GlanceModifier.fillMaxWidth().padding(top = 10.dp)) {
                for (session in sessions.subList(1, 1 + extra)) {
                    CompactRow(key, server, session, now, extraRow - 1.dp)
                }
            }
        }
        if (!showFooter) return@Column
        Spacer(GlanceModifier.defaultWeight())
        Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            val working = sessions.count { workingNow(server, it, now) }
            if (working > 0) {
                HomeWidgetWorking()
                Spacer(GlanceModifier.width(5.dp))
            }
            val text = if (working > 0) localizedPlural(R.plurals.system_home_widget_sessions_working, working, working) else ""
            Text(text, modifier = GlanceModifier.defaultWeight(), style = HomeWidgetText.caption(), maxLines = 1)
            val others = sessions.drop(1 + extra).count { !workingNow(server, it, now) }
            if (others > 0) {
                Text(localized(R.string.system_home_widget_sessions_others, others), style = HomeWidgetText.caption(colors.tertiaryText), maxLines = 1)
            }
        }
    }
}

@Composable
private fun Header(server: HomeWidgetData.Server, sessions: List<Session>, now: Long, width: Dp) {
    val context = LocalContext.current
    val colors = homeWidgetColors
    val offline = server.refreshFailedAt != 0L
    HomeWidgetHeader(
        title = localized(R.string.system_home_widget_sessions_title),
        modifier = GlanceModifier.height(HEADER_HEIGHT).padding(start = 13.dp, end = 2.dp),
        detail = if (offline) localized(R.string.system_home_widget_sessions_offline, clock(context, server.syncedAt)) else summary(server, sessions, now),
        detailColor = if (offline) colors.warning else colors.secondaryText,
        detailIcon = if (offline) CoreR.drawable.ms_wifi_off else null,
    ) {
        if (width >= 260.dp) {
            IconControl(CoreR.drawable.ms_refresh, localized(R.string.system_home_widget_sessions_refresh), actionRunCallback<SessionsRefreshAction>())
        }
        if (width >= 300.dp && !offline) {
            IconControl(CoreR.drawable.ms_edit_square, localized(R.string.system_new_session), newSession(context))
        }
    }
}

private fun summary(server: HomeWidgetData.Server, sessions: List<Session>, now: Long): String {
    val waiting = sessions.count { it.status == Status.NeedsInput }
    val working = sessions.count { workingNow(server, it, now) }
    val needsYou = localizedPlural(R.plurals.system_home_widget_sessions_needs_you, waiting, waiting)
    val busy = localizedPlural(R.plurals.system_home_widget_sessions_working, working, working)
    return when {
        waiting > 0 && working > 0 -> localized(R.string.system_home_widget_sessions_summary, needsYou, busy)
        waiting > 0 -> needsYou
        working > 0 -> busy
        else -> ""
    }
}

@Composable
private fun Empty() {
    val context = LocalContext.current
    Column(GlanceModifier.fillMaxSize(), verticalAlignment = Alignment.CenterVertically, horizontalAlignment = Alignment.CenterHorizontally) {
        Text(localized(R.string.system_home_widget_sessions_empty), style = HomeWidgetText.body(homeWidgetColors.secondaryText), maxLines = 1)
        Spacer(GlanceModifier.height(10.dp))
        HomeWidgetButton(localized(R.string.system_new_session), newSession(context), GlanceModifier.width(136.dp), primary = true)
    }
}

/** A session below the 2x2's top one: badge, one-line title, and its dot or ring. */
@Composable
private fun CompactRow(key: String, server: HomeWidgetData.Server, session: Session, now: Long, height: Dp) {
    val context = LocalContext.current
    val colors = homeWidgetColors
    Column(GlanceModifier.fillMaxWidth()) {
        Box(GlanceModifier.fillMaxWidth().height(1.dp).background(colors.border)) {}
        Row(
            modifier = GlanceModifier.fillMaxWidth().height(height).clickable(openSession(context, key, session.id)),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            HomeWidgetProjectBadge(session, size = 16.dp)
            Spacer(GlanceModifier.width(8.dp))
            Text(session.title, modifier = GlanceModifier.defaultWeight(), style = HomeWidgetText.body(colors.text), maxLines = 1)
            Spacer(GlanceModifier.width(6.dp))
            if (session.status == Status.NeedsInput) HomeWidgetDot(colors.attention, size = 7.dp)
            if (session.status == Status.Unread) HomeWidgetDot(colors.signal, size = 7.dp)
            if (workingNow(server, session, now)) HomeWidgetWorking(size = 11.dp)
        }
    }
}

@Composable
private fun SessionRow(key: String, server: HomeWidgetData.Server, session: Session, now: Long, divider: Boolean, showTime: Boolean, height: Dp) {
    val context = LocalContext.current
    val colors = homeWidgetColors
    Column(GlanceModifier.fillMaxWidth()) {
        if (divider) Box(GlanceModifier.fillMaxWidth().height(1.dp).background(colors.border)) {}
        Row(
            modifier = GlanceModifier.fillMaxWidth().height(height).clickable(openSession(context, key, session.id)),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            HomeWidgetProjectBadge(session)
            Spacer(GlanceModifier.width(12.dp))
            Column(GlanceModifier.defaultWeight()) {
                val dim = server.refreshFailedAt != 0L
                Text(session.title, style = HomeWidgetText.title(if (dim) colors.secondaryText else colors.text), maxLines = 1)
                Spacer(GlanceModifier.height(2.dp))
                StatusLine(server, session, now, detail = true, dim = dim)
            }
            Spacer(GlanceModifier.width(8.dp))
            if (session.status == Status.NeedsInput) {
                HomeWidgetDot(colors.attention, size = 7.dp)
                return@Row
            }
            if (session.status == Status.Unread) HomeWidgetDot(colors.signal, size = 7.dp)
            if (showTime) {
                Spacer(GlanceModifier.width(8.dp))
                Text(clock(context, session.updatedAt), style = HomeWidgetText.caption(colors.tertiaryText), maxLines = 1)
            }
        }
    }
}

/** The status word, then what a needs-input row asks or the project when [detail] is on; all tertiary when [dim]. */
@Composable
private fun StatusLine(server: HomeWidgetData.Server, session: Session, now: Long, detail: Boolean, dim: Boolean = false) {
    val colors = homeWidgetColors
    val working = workingNow(server, session, now)
    val other = if (dim) colors.tertiaryText else colors.secondaryText
    val (word, statusColor) = when (session.status) {
        Status.NeedsInput -> localized(R.string.system_home_widget_sessions_needs_input) to colors.warning
        Status.Working -> if (working) {
            localized(R.string.system_home_widget_sessions_working_now) to colors.secondaryText
        } else {
            localized(R.string.system_home_widget_sessions_last_seen_working) to colors.tertiaryText
        }
        Status.Unread -> localized(R.string.system_home_widget_sessions_done) to colors.secondaryText
        Status.Failed -> localized(R.string.system_home_widget_sessions_failed) to colors.danger
        Status.Idle -> null to colors.secondaryText
    }
    val color = if (dim) colors.tertiaryText else statusColor
    val asked = if (detail && session.status == Status.NeedsInput) asked(server, session) else null
    val project = if (detail) session.projectName else null
    Row(GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        if (working) {
            HomeWidgetWorking(size = 11.dp)
            Spacer(GlanceModifier.width(5.dp))
        }
        if (word != null) Text(word, style = HomeWidgetText.caption(color), maxLines = 1)
        if (word != null && (asked != null || project != null)) {
            Text(" · ", style = HomeWidgetText.caption(colors.tertiaryText), maxLines = 1)
        }
        if (asked != null) {
            val style = if (asked.isCode) HomeWidgetText.code(other) else HomeWidgetText.caption(other)
            Text(asked.text, modifier = GlanceModifier.defaultWeight(), style = style, maxLines = 1)
        } else if (project != null) {
            Text(project, modifier = GlanceModifier.defaultWeight(), style = HomeWidgetText.caption(other), maxLines = 1)
        }
    }
}

private class Asked(val text: String, val isCode: Boolean)

/** The newest saved request's command or question for [session]. */
private fun asked(server: HomeWidgetData.Server, session: Session): Asked? {
    val message = server.requests.lastOrNull { it.message.sessionID == session.id }?.message ?: return null
    val command = message.permission?.resources?.firstOrNull()?.lineSequence()?.firstOrNull()?.trim()
    if (!command.isNullOrEmpty()) return Asked(command, isCode = true)
    val question = message.form?.fields?.firstOrNull()?.title ?: message.body
    if (message.form != null && !question.isNullOrBlank()) return Asked(question.trim(), isCode = false)
    return null
}

private fun workingNow(server: HomeWidgetData.Server, session: Session, now: Long): Boolean =
    session.status == Status.Working && now - server.workingSeenAt(session) <= SessionsWidget.WORKING_FRESH_MILLIS

@Composable
private fun Mark() {
    Image(
        provider = ImageProvider(R.drawable.ic_opencode_mark),
        contentDescription = null,
        modifier = GlanceModifier.size(16.dp),
        colorFilter = ColorFilter.tint(homeWidgetColors.text),
    )
}

@Composable
private fun IconControl(icon: Int, label: String, onClick: Action) {
    Box(GlanceModifier.size(44.dp, 48.dp).clickable(onClick), contentAlignment = Alignment.Center) {
        Image(
            provider = ImageProvider(icon),
            contentDescription = label,
            modifier = GlanceModifier.size(16.dp),
            colorFilter = ColorFilter.tint(homeWidgetColors.secondaryText),
        )
    }
}

private fun openSession(context: Context, key: String, id: String): Action =
    actionStartActivity(OpenCodeControls.intent(context, OpenCodeControlKind.OPEN_SESSION, ScopedID(key, id).rawValue))

private fun newSession(context: Context): Action =
    actionStartActivity(OpenCodeControls.intent(context, OpenCodeControlKind.NEW_SESSION, null))

/** A clock time today, otherwise a date: a widget can't tick, so never "2m ago". */
private fun clock(context: Context, millis: Long): String {
    val flags = if (DateUtils.isToday(millis)) {
        DateUtils.FORMAT_SHOW_TIME
    } else {
        DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH or DateUtils.FORMAT_NO_YEAR
    }
    return DateUtils.formatDateTime(context, millis, flags)
}
