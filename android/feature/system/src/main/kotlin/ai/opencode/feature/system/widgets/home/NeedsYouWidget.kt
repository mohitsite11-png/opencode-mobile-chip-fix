package ai.opencode.feature.system.widgets.home

import ai.opencode.core.strings.localized
import ai.opencode.core.strings.localizedPlural
import ai.opencode.feature.system.R
import ai.opencode.feature.system.intents.SystemActionActivity
import ai.opencode.feature.system.notifications.PushMessage
import ai.opencode.feature.system.notifications.PushNotifications
import ai.opencode.feature.system.notifications.PushShown
import android.content.Context
import androidx.compose.runtime.Composable
import androidx.compose.ui.unit.DpSize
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
import androidx.glance.appwidget.action.actionSendBroadcast
import androidx.glance.appwidget.action.actionStartActivity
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
import androidx.glance.text.TextStyle
import androidx.glance.unit.ColorProvider

/** The oldest permission or question waiting for the person, with the buttons that answer it. */
class NeedsYouWidget : HomeWidget() {
    override val sizeMode = SizeMode.Exact

    @Composable
    override fun Content(data: HomeWidgetData) {
        val server = data.current
        if (server == null) {
            HomeWidgetNotPaired()
            return
        }
        val size = LocalSize.current
        val narrow = size.width.value < WIDE_WIDTH
        val request = server.requests.firstOrNull()
        val scale = LocalContext.current.resources.configuration.fontScale
        val label = if (narrow) null else request?.let { shellLabel(it.message) }
        val shown = request?.let { PushShown.from(it.message, codeColumns(size.width.value, scale, label)) }
        val sessionID = request?.message?.sessionID
        HomeWidgetCard {
            if (request == null || shown == null || sessionID == null) {
                if (narrow) CaughtUpNarrow(server) else CaughtUp(server)
            } else {
                Waiting(server, request, shown, sessionID, label, size, narrow)
            }
        }
    }
}

class NeedsYouWidgetReceiver : GlanceAppWidgetReceiver() {
    override val glanceAppWidget: GlanceAppWidget = NeedsYouWidget()
}

@Composable
private fun CaughtUpNarrow(server: HomeWidgetData.Server) {
    Column(modifier = GlanceModifier.fillMaxSize().padding(PADDING.dp).clickable(openApp(LocalContext.current))) {
        Mark(16)
        Spacer(GlanceModifier.defaultWeight())
        CaughtUpText(server, Alignment.Horizontal.Start)
    }
}

@Composable
private fun CaughtUp(server: HomeWidgetData.Server) {
    val context = LocalContext.current
    val size = LocalSize.current
    Column(
        modifier = GlanceModifier.fillMaxSize().padding(PADDING.dp).clickable(openApp(context)),
        verticalAlignment = Alignment.CenterVertically,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        HomeWidgetWordmark(if (size.width.value >= 300 && size.height.value >= 150) 190.dp else 156.dp)
        Spacer(GlanceModifier.height(16.dp))
        CaughtUpText(server, Alignment.Horizontal.CenterHorizontally)
    }
}

@Composable
private fun CaughtUpText(server: HomeWidgetData.Server, alignment: Alignment.Horizontal) {
    val working = server.sessions.count { it.status == HomeWidgetData.Status.Working }
    Column(horizontalAlignment = alignment) {
        Text(localized(R.string.system_home_widget_needs_you_caught_up), style = HomeWidgetText.title(), maxLines = 2)
        if (working > 0) {
            Spacer(GlanceModifier.height(2.dp))
            Row(verticalAlignment = Alignment.CenterVertically) {
                HomeWidgetWorking()
                Spacer(GlanceModifier.width(5.dp))
                Text(localizedPlural(R.plurals.system_home_widget_needs_you_working, working, working), style = HomeWidgetText.caption(), maxLines = 1)
            }
        }
    }
}

/** The oldest request with the buttons or option rows that answer it, as far as they fit. */
@Composable
private fun Waiting(
    server: HomeWidgetData.Server,
    request: HomeWidgetData.Request,
    shown: PushShown,
    sessionID: String,
    label: String?,
    size: DpSize,
    narrow: Boolean,
) {
    val context = LocalContext.current
    val colors = homeWidgetColors
    val scale = context.resources.configuration.fontScale
    val width = size.width.value - 2 * PADDING
    val message = request.message
    val target = PushNotifications.Target(request.ref, request.key, sessionID, shown.title)
    val open = openSession(context, request.ref, sessionID)
    val session = server.sessions.firstOrNull { it.id == sessionID }
    val titleLine = maxOf(20f, 19 * scale)
    val header = if (narrow) 20 + 6 + titleLine else titleLine
    // The height left for the request once the padding, the header and the gaps around the body are taken.
    val body = size.height.value - 2 * PADDING - TOP_EXTRA - header - 10 - 10
    val summary = 17 * scale + 8 + CODE_PADDING
    val isPermission = shown.kind == PushShown.Kind.Permission

    val buttons = mutableListOf<Pair<String, Action>>()
    var primary = -1
    val options = mutableListOf<Option>()
    var footer: String? = null
    var codeLines = 0
    val code = wrappedCode(shown, label, size.width.value, scale)
    val permission = message.permission
    val form = message.form
    val field = form?.fields?.firstOrNull()
    val canAnswer = PushShown.Action.Open !in shown.actions
    if (isPermission && permission != null && canAnswer) {
        for (action in shown.actions) {
            val text: Int
            val decision: String
            when (action) {
                PushShown.Action.Deny -> { text = R.string.system_push_action_deny; decision = "reject" }
                PushShown.Action.AlwaysAllow -> { text = R.string.system_push_action_always_allow; decision = "always" }
                PushShown.Action.Allow -> { text = if (narrow) R.string.system_push_action_allow else R.string.system_home_widget_needs_you_allow_once; decision = "once" }
                else -> continue
            }
            // The narrow widget has room for two short buttons.
            if (narrow && decision == "always") continue
            if (decision == "once") primary = buttons.size
            buttons += localized(text) to actionSendBroadcast(PushNotifications.permissionIntent(context, target, permission, decision))
        }
        codeLines = ((body - summary - buttonsHeight(buttons, primary, width, scale)) / (CODE_LINE * scale)).toInt()
        // Nothing is allowed without the whole command in view.
        if (code.size > codeLines) buttons.clear()
    } else if (shown.kind == PushShown.Kind.Question && form != null && field != null && canAnswer) {
        val rows = mutableListOf<Option>()
        for ((index, row) in shown.rows.withIndex()) {
            val lines = textLines(row.label, width - 26, scale, LABEL_CHARACTER)
            // A choice is answered only with its whole label in view.
            if (lines > 2) break
            rows += Option(row.label, lines, actionSendBroadcast(PushNotifications.answerIntent(context, target, form, field, row.value, "row$index")))
        }
        val room = body - textLines(shown.text, width, scale, BODY_CHARACTER) * BODY_LINE * scale
        val beforeFooter = fitting(rows, room - FOOTER * scale, scale)
        var fit = fitting(rows, room, scale)
        val all = fit == shown.rows.size && shown.more == 0
        // Choices left out need the footer's line to say so.
        if (!all) fit = beforeFooter
        options += rows.take(fit)
        val hidden = shown.more + shown.rows.size - fit
        if (fit > 0 && !all) {
            footer = localizedPlural(R.plurals.system_push_question_more_options, hidden, hidden)
        } else if (fit > 0 && fit == beforeFooter && PushShown.Action.AnswerTyped in shown.actions) {
            footer = localized(R.string.system_home_widget_needs_you_type_reply)
        }
    }
    if (buttons.isEmpty() && options.isEmpty()) {
        var asked = (if (isPermission) 17f else BODY_LINE) * scale
        if (isPermission && code.isNotEmpty()) {
            codeLines = ((body - summary - BUTTON) / (CODE_LINE * scale)).toInt()
            // Open gives way before the command is hidden altogether.
            if (codeLines < 1) codeLines = ((body - summary) / (CODE_LINE * scale)).toInt()
            if (codeLines > 0) asked = summary + minOf(code.size, codeLines) * CODE_LINE * scale
        }
        if (body - asked >= BUTTON) {
            buttons += localized(R.string.system_push_action_open) to open
            primary = 0
        }
    }

    Column(modifier = GlanceModifier.fillMaxSize().padding(start = PADDING.dp, end = PADDING.dp, top = (PADDING + TOP_EXTRA).dp, bottom = PADDING.dp)) {
        val position = if (server.requests.size > 1) localized(R.string.system_home_widget_needs_you_position, 1, server.requests.size) else null
        val title = HomeWidgetText.title().copy(fontWeight = FontWeight.Bold)
        if (narrow) {
            Column(modifier = GlanceModifier.fillMaxWidth().clickable(open)) {
                Row(modifier = GlanceModifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    if (session != null) HomeWidgetProjectBadge(session) else Mark(16)
                    Spacer(GlanceModifier.defaultWeight())
                    if (position != null) Text(position, style = HomeWidgetText.caption(colors.tertiaryText), maxLines = 1)
                }
                Spacer(GlanceModifier.height(6.dp))
                Text(shown.title, style = title, maxLines = 1)
            }
        } else {
            Row(modifier = GlanceModifier.fillMaxWidth().clickable(open), verticalAlignment = Alignment.CenterVertically) {
                if (session != null) {
                    HomeWidgetProjectBadge(session)
                    Spacer(GlanceModifier.width(8.dp))
                }
                Text(shown.title, modifier = GlanceModifier.defaultWeight(), style = title, maxLines = 1)
                if (position != null) {
                    Spacer(GlanceModifier.width(8.dp))
                    Text(position, style = HomeWidgetText.caption(colors.tertiaryText), maxLines = 1)
                }
            }
        }
        Spacer(GlanceModifier.height(10.dp))
        // A question's choices sit right under it; otherwise the buttons sit at the bottom.
        val bodyModifier = if (options.isEmpty()) GlanceModifier.fillMaxWidth().defaultWeight() else GlanceModifier.fillMaxWidth()
        Column(modifier = bodyModifier.clickable(open)) {
            if (isPermission) {
                Text(shown.expandedText, style = HomeWidgetText.caption(), maxLines = 1)
                if (code.isNotEmpty() && codeLines > 0) {
                    Spacer(GlanceModifier.height(8.dp))
                    HomeWidgetCode(code.joinToString("\n"), maxLines = codeLines, label = label)
                }
            } else {
                var taken = if (buttons.isEmpty()) 0f else BUTTON
                if (options.isNotEmpty()) taken = optionsHeight(options, scale) + if (footer == null) 0f else FOOTER * scale
                Text(shown.text, style = HomeWidgetText.title(), maxLines = maxOf(1, ((body - taken) / (BODY_LINE * scale)).toInt()))
            }
        }
        Spacer(GlanceModifier.height(10.dp))
        if (request.answering) {
            Box(modifier = GlanceModifier.fillMaxWidth().height(BUTTON.dp), contentAlignment = Alignment.Center) {
                Text(localized(R.string.system_home_widget_needs_you_sending), style = HomeWidgetText.caption(), maxLines = 1)
            }
            return@Column
        }
        if (options.isEmpty()) {
            if (buttons.isNotEmpty()) Buttons(buttons, primary, width, scale)
            return@Column
        }
        Column(modifier = GlanceModifier.fillMaxWidth()) {
            for ((index, option) in options.withIndex()) {
                if (index > 0) Spacer(GlanceModifier.height(OPTION_GAP.dp))
                HomeWidgetSurface(
                    modifier = GlanceModifier.fillMaxWidth().height(optionHeight(option.lines, scale).dp).clickable(option.action),
                    contentAlignment = Alignment.CenterStart,
                ) {
                    Text(
                        option.label,
                        modifier = GlanceModifier.padding(horizontal = 12.dp),
                        style = HomeWidgetText.body().copy(fontWeight = FontWeight.Medium),
                        maxLines = option.lines,
                    )
                }
            }
        }
        if (footer == null) return@Column
        Spacer(GlanceModifier.defaultWeight())
        Box(modifier = GlanceModifier.fillMaxWidth().height((FOOTER * scale).dp).clickable(open), contentAlignment = Alignment.BottomStart) {
            Text(footer, style = HomeWidgetText.caption(), maxLines = 1)
        }
    }
}

/** One of a question's choices: a full-width row, since a choice is usually a phrase. */
private class Option(val label: String, val lines: Int, val action: Action)

private fun optionHeight(lines: Int, scale: Float): Float = lines * BODY_LINE * scale + 22

private fun optionsHeight(options: List<Option>, scale: Float): Float {
    var height = -OPTION_GAP
    for (option in options) height += optionHeight(option.lines, scale) + OPTION_GAP
    return height
}

/** How many of [options], from the first, fit whole in [room]. */
private fun fitting(options: List<Option>, room: Float, scale: Float): Int {
    var count = 0
    while (count < options.size && optionsHeight(options.take(count + 1), scale) <= room) count++
    return count
}

/** The command's lines. Wrapped here, so the system's own break points (after "/", before ".") never apply. */
private fun wrappedCode(shown: PushShown, label: String?, width: Float, scale: Float): List<String> {
    val code = mutableListOf<String>()
    for (line in shown.code) {
        val text = if (label != null) line.removePrefix("$ ") else line
        for (wrapped in PushShown.wrapped(text, codeColumns(width, scale, label))) code += wrapped.replace(' ', '\u00A0')
    }
    return code
}

/** The code box's "Shell" label, for a command. */
private fun shellLabel(message: PushMessage): String? =
    if (message.permission?.action == "shell") localized(R.string.system_home_widget_needs_you_shell) else null

/**
 * Side by side in equal widths when every label fits, else at their own widths with the filled one (if any) taking the rest,
 * else the others side by side above the filled one, else one per line.
 */
@Composable
private fun Buttons(buttons: List<Pair<String, Action>>, primary: Int, width: Float, scale: Float) {
    val equal = fitsEqually(buttons, width, scale)
    if (equal || fitsInARow(buttons, width, scale)) {
        Row(modifier = GlanceModifier.fillMaxWidth()) {
            for ((index, button) in buttons.withIndex()) {
                if (index > 0) Spacer(GlanceModifier.width(6.dp))
                val modifier = if (equal || primary < 0 || index == primary) GlanceModifier.defaultWeight() else GlanceModifier.width(buttonWidth(button.first, scale).dp)
                HomeWidgetButton(button.first, button.second, modifier, primary = index == primary)
            }
        }
        return
    }
    val others = buttons.filterIndexed { index, _ -> index != primary }
    if (primary >= 0 && others.size > 1 && fitsEqually(others, width, scale)) {
        Column(modifier = GlanceModifier.fillMaxWidth()) {
            Row(modifier = GlanceModifier.fillMaxWidth()) {
                for ((index, button) in others.withIndex()) {
                    if (index > 0) Spacer(GlanceModifier.width(6.dp))
                    HomeWidgetButton(button.first, button.second, GlanceModifier.defaultWeight())
                }
            }
            Spacer(GlanceModifier.height(6.dp))
            HomeWidgetButton(buttons[primary].first, buttons[primary].second, GlanceModifier.fillMaxWidth(), primary = true)
        }
        return
    }
    Column(modifier = GlanceModifier.fillMaxWidth()) {
        for ((index, button) in buttons.withIndex()) {
            if (index > 0) Spacer(GlanceModifier.height(6.dp))
            HomeWidgetButton(button.first, button.second, GlanceModifier.fillMaxWidth(), primary = index == primary)
        }
    }
}

private fun fitsEqually(buttons: List<Pair<String, Action>>, width: Float, scale: Float): Boolean {
    var widest = 0f
    for ((label, _) in buttons) widest = maxOf(widest, buttonWidth(label, scale))
    return buttons.size * (widest + 6) - 6 <= width
}

private fun fitsInARow(buttons: List<Pair<String, Action>>, width: Float, scale: Float): Boolean {
    var needed = -6f
    for ((label, _) in buttons) needed += buttonWidth(label, scale) + 6
    return needed <= width
}

/** The label at the button text's average character width, with the button's padding and hairline. */
private fun buttonWidth(label: String, scale: Float): Float = label.length * LABEL_CHARACTER * scale + 28

private fun buttonsHeight(buttons: List<Pair<String, Action>>, primary: Int, width: Float, scale: Float): Float {
    if (buttons.isEmpty()) return 0f
    if (fitsEqually(buttons, width, scale) || fitsInARow(buttons, width, scale)) return BUTTON
    val others = buttons.filterIndexed { index, _ -> index != primary }
    if (primary >= 0 && others.size > 1 && fitsEqually(others, width, scale)) return 2 * BUTTON + 6
    return buttons.size * (BUTTON + 6) - 6
}

/** Roughly how many lines [text] wraps to at an average [character] width. */
private fun textLines(text: String, width: Float, scale: Float, character: Float): Int {
    val perLine = maxOf(1, (width / (character * scale)).toInt())
    return (text.length + perLine - 1) / perLine
}

/** How many monospaced characters fit across the code box at the widget's [width], beside its [label] on every line. */
private fun codeColumns(width: Float, scale: Float, label: String?): Int {
    var room = width - 2 * PADDING - 2 * CODE_INSET
    if (label != null) room -= label.length * LABEL_CHARACTER * scale + 8
    return (room / (CODE_CHARACTER * scale)).toInt()
}

@Composable
private fun Mark(size: Int, color: ColorProvider = homeWidgetColors.text) {
    Image(
        provider = ImageProvider(R.drawable.ic_opencode_mark),
        contentDescription = null,
        modifier = GlanceModifier.size(size.dp),
        colorFilter = ColorFilter.tint(color),
    )
}

private fun openSession(context: Context, ref: String, sessionID: String): Action =
    actionStartActivity(SystemActionActivity.pushIntent(context, ref, sessionID))

private fun openApp(context: Context): Action =
    actionStartActivity(requireNotNull(context.packageManager.getLaunchIntentForPackage(context.packageName)))

private const val PADDING = 12
private const val WIDE_WIDTH = 250f
private const val BUTTON = 40f
private const val BODY_LINE = 18f
private const val BODY_CHARACTER = 7f
private const val LABEL_CHARACTER = 6.8f
private const val CODE_LINE = 16f
// A monospaced 12sp advance is 7.2dp; the margin keeps a wrapped line from wrapping again.
private const val CODE_CHARACTER = 7.6f
private const val CODE_INSET = 9f
private const val TOP_EXTRA = 4f
private const val CODE_PADDING = 22f
private const val OPTION_GAP = 4f
private const val FOOTER = 20f
