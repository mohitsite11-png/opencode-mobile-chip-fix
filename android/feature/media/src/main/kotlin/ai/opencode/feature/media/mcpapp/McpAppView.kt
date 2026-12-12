package ai.opencode.feature.media.mcpapp

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.core.ui.OpenCodeIcon
import ai.opencode.core.ui.OpenCodeTextStyles
import ai.opencode.core.ui.OpenCodeTheme
import ai.opencode.core.ui.SFSymbol
import ai.opencode.core.ui.appFormattingLocale
import ai.opencode.core.ui.drawerPanHorizontalScroller
import ai.opencode.feature.media.AgentImageRowAnchor
import ai.opencode.feature.media.BrowserThemeContext
import ai.opencode.feature.media.R
import ai.opencode.feature.media.TranscriptMetrics
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeJSONValue
import ai.opencode.server.model.OpenCodeToolCall
import android.annotation.SuppressLint
import android.graphics.Color
import android.view.MotionEvent
import android.view.ViewGroup
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.WebViewCompat
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlin.math.sign

private sealed interface McpAppLoad {
    data object Loading : McpAppLoad
    class Failed(val message: String?) : McpAppLoad
    class Loaded(val document: McpAppDocument) : McpAppLoad
}

/** A tool call's MCP App, live under the call: the view its MCP server sent, drawing the call's result. */
@Composable
fun McpAppView(
    app: OpenCodeToolCall.McpApp,
    server: OpenCodeServer,
    directory: String?,
    sessionID: String,
    onOpenLink: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = OpenCodeTheme.colors
    val shape = RoundedCornerShape(TranscriptMetrics.controlCornerRadius)
    val client = remember { dependency(OpenCodeClient) }
    var attempt by remember { mutableIntStateOf(0) }
    var load by remember { mutableStateOf<McpAppLoad>(McpAppLoad.Loading) }
    var height by rememberSaveable { mutableIntStateOf(McpApp.INITIAL_HEIGHT) }
    val row = remember { AgentImageRowAnchor() }
    AgentImageRowAnchor.Placement(row)
    fun show(next: McpAppLoad) {
        row.revised()
        load = next
    }
    LaunchedEffect(attempt) {
        val next = try {
            val contents = client.mcpAppResource(server, directory, sessionID, app.server, app.resourceUri)
            McpApp.document(contents, app.resourceUri)?.let(McpAppLoad::Loaded) ?: McpAppLoad.Failed(null)
        } catch (error: OpenCodeClientError) {
            McpAppLoad.Failed(error.message)
        }
        show(next)
    }
    when (val current = load) {
        McpAppLoad.Loading -> {
            val loading = stringResource(R.string.media_mcp_app_loading)
            Box(
                modifier.fillMaxWidth().height(height.dp).border(0.5.dp, colors.border, shape).semantics { contentDescription = loading },
                contentAlignment = Alignment.Center,
            ) { CircularProgressIndicator() }
        }
        is McpAppLoad.Failed -> Row(
            modifier
                .widthIn(max = 320.dp)
                .fillMaxWidth()
                .heightIn(min = 48.dp)
                .clip(shape)
                .background(colors.userBubble, shape)
                .clickable(onClickLabel = stringResource(R.string.media_try_again_label), role = Role.Button) {
                    show(McpAppLoad.Loading)
                    attempt += 1
                }
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            OpenCodeIcon(SFSymbol.ExclamationmarkTriangle, contentDescription = null, tint = colors.secondaryText)
            Column(Modifier.weight(1f)) {
                Text(stringResource(R.string.media_mcp_app_failed, app.server), style = OpenCodeTextStyles.subheadline, color = colors.text)
                current.message?.let { Text(it, style = OpenCodeTextStyles.footnote, color = colors.secondaryText) }
            }
            OpenCodeIcon(SFSymbol.ArrowClockwise, contentDescription = null, tint = colors.tertiaryText)
        }
        is McpAppLoad.Loaded -> McpAppFrame(
            document = current.document,
            app = app,
            client = client,
            server = server,
            directory = directory,
            sessionID = sessionID,
            onOpenLink = onOpenLink,
            onResize = { next ->
                if (next != height) {
                    row.revised()
                    height = next
                }
            },
            onGone = { show(McpAppLoad.Failed(null)) },
            modifier = modifier
                .fillMaxWidth()
                .height(height.dp)
                .clip(shape)
                .then(if (current.document.border) Modifier.border(0.5.dp, colors.border, shape) else Modifier),
        )
    }
}

@SuppressLint("SetJavaScriptEnabled", "ClickableViewAccessibility")
@Composable
private fun McpAppFrame(
    document: McpAppDocument,
    app: OpenCodeToolCall.McpApp,
    client: OpenCodeClient,
    server: OpenCodeServer,
    directory: String?,
    sessionID: String,
    onOpenLink: (String) -> Unit,
    onResize: (Int) -> Unit,
    onGone: () -> Unit,
    modifier: Modifier,
) {
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    val title = stringResource(R.string.media_mcp_app_title, app.server)
    val isDark = OpenCodeTheme.colors.isDark
    val currentTheme by rememberUpdatedState(if (isDark) "dark" else "light")
    // The view reads `prefers-color-scheme` from the WebView's context theme, kept the app's.
    val themed = remember { BrowserThemeContext(context) }
    val currentServer by rememberUpdatedState(server)
    val currentOnOpenLink by rememberUpdatedState(onOpenLink)
    // The host page's end of the message port, known once the view has sent its first message.
    var port by remember { mutableStateOf<JavaScriptReplyProxy?>(null) }
    val bridge = remember {
        McpAppBridge(
            csp = document.csp,
            toolInput = OpenCodeJSONValue.toElement(app.input),
            toolResult = OpenCodeJSONValue.toElement(app.result),
            version = context.packageManager.getPackageInfo(context.packageName, 0).versionName.orEmpty(),
            locale = appFormattingLocale().toLanguageTag(),
            theme = { currentTheme },
            call = { name, arguments -> client.callMCPAppTool(currentServer, directory, sessionID, app.server, name, arguments) },
            read = { uri -> client.mcpAppResource(currentServer, directory, sessionID, app.server, uri) },
            openLink = { currentOnOpenLink(it) },
            resize = onResize,
            post = { message -> port?.postMessage(message.toString()) },
        )
    }
    AndroidView(
        factory = {
            themed.isDark = isDark
            WebView(themed).apply {
                // Wrap-content params make the WebView lay the page out with no height, whatever size it is given.
                layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT)
                settings.javaScriptEnabled = true
                settings.allowFileAccess = false
                settings.allowContentAccess = false
                setBackgroundColor(Color.TRANSPARENT)
                // A drag scrolls a view taller than its box while it can; any other drag is the transcript's.
                var downY = 0f
                setOnTouchListener { view, event ->
                    if (event.actionMasked == MotionEvent.ACTION_DOWN) downY = event.y
                    if (event.actionMasked == MotionEvent.ACTION_MOVE && event.y != downY && view.canScrollVertically((downY - event.y).sign.toInt())) {
                        view.parent.requestDisallowInterceptTouchEvent(true)
                    }
                    false
                }
                webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean = true

                    override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                        AppLog.app.notice("MCP App renderer ended crashed=" + detail.didCrash())
                        onGone()
                        return true
                    }
                }
                WebViewCompat.addWebMessageListener(this, "openCodeHost", setOf(McpApp.ORIGIN)) { _, message, _, _, replyProxy ->
                    val json = runCatching { Json.parseToJsonElement(message.data.orEmpty()) as? JsonObject }.getOrNull()
                    if (json != null) {
                        port = replyProxy
                        scope.launch { bridge.receive(json) }
                    }
                }
                loadDataWithBaseURL(McpApp.ORIGIN, McpApp.hostPage(document, title), "text/html", "utf-8", null)
            }
        },
        update = { view ->
            if (themed.isDark != isDark) {
                themed.isDark = isDark
                view.dispatchConfigurationChanged(view.resources.configuration)
                bridge.themeChanged()
            }
        },
        onRelease = WebView::destroy,
        // Nothing here can see whether the view scrolls sideways inside, so a sideways drag on it is the view's.
        modifier = modifier.drawerPanHorizontalScroller({ true }, { true }),
    )
}
