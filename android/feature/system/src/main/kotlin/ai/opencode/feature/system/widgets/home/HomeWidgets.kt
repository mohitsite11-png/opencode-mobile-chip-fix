package ai.opencode.feature.system.widgets.home

import ai.opencode.core.dependencies.AppContext
import ai.opencode.core.dependencies.DependencyKey
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.feature.system.SessionDirectory
import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.Intent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.io.File
import kotlin.time.Duration.Companion.seconds

/** The widgets' data, in memory and in `filesDir/system-widgets.json`. */
internal object HomeWidgetStore {
    private const val FILE_NAME = "system-widgets.json"
    private val lock = Any()
    private val state = MutableStateFlow<HomeWidgetData?>(null)

    /** Null until [load] has read the file. */
    val data: StateFlow<HomeWidgetData?> = state.asStateFlow()

    fun load(context: Context): HomeWidgetData = synchronized(lock) {
        state.value ?: read(file(context)).also { state.value = it }
    }

    /** Applies [change], saves it and redraws the widgets when it changed anything. */
    fun update(context: Context, change: (HomeWidgetData) -> HomeWidgetData) {
        val changed = synchronized(lock) {
            val old = load(context)
            val next = change(old)
            if (next != old) {
                state.value = next
                write(file(context), next)
            }
            next != old
        }
        if (changed) HomeWidgets.redraw(context)
    }

    private fun file(context: Context): File = File(context.filesDir, FILE_NAME)

    private fun read(file: File): HomeWidgetData {
        val text = runCatching { file.readText() }.getOrNull() ?: return HomeWidgetData()
        val data = runCatching { SessionDirectory.json.decodeFromString(HomeWidgetData.serializer(), text) }.getOrNull()
        return data?.takeIf { it.version == HomeWidgetData.CURRENT_VERSION } ?: HomeWidgetData()
    }

    private fun write(file: File, data: HomeWidgetData) {
        runCatching {
            val temporary = File(file.parentFile, ".${file.name}.tmp")
            temporary.writeText(SessionDirectory.json.encodeToString(HomeWidgetData.serializer(), data))
            java.nio.file.Files.move(
                temporary.toPath(), file.toPath(),
                java.nio.file.StandardCopyOption.ATOMIC_MOVE, java.nio.file.StandardCopyOption.REPLACE_EXISTING,
            )
        }.onFailure { AppLog.app.error { "Couldn’t save widget data: ${it::class.java.simpleName}" } }
    }
}

/** The redesigned home-screen widgets as a group: every receiver in this package. */
object HomeWidgets {
    private val PACKAGE = HomeWidgets::class.java.packageName + "."

    /** Asks every placed widget to draw again, whether or not its process was alive to see the change. */
    fun redraw(context: Context) {
        val manager = AppWidgetManager.getInstance(context) ?: return
        for (provider in manager.getInstalledProvidersForPackage(context.packageName, null)) {
            if (!provider.provider.className.startsWith(PACKAGE)) continue
            val ids = manager.getAppWidgetIds(provider.provider)
            if (ids.isEmpty()) continue
            val intent = Intent(AppWidgetManager.ACTION_APPWIDGET_UPDATE)
                .setComponent(provider.provider)
                .putExtra(AppWidgetManager.EXTRA_APPWIDGET_IDS, ids)
            context.sendBroadcast(intent)
        }
    }
}

/** Where Home hands the widgets its sessions. */
class HomeWidgetsClient(
    /** A server's sessions and their status, for the server on screen. Bursts are written once. */
    val publish: (serverKey: String, sessions: List<HomeWidgetData.Session>) -> Unit,
) {
    companion object Key : DependencyKey<HomeWidgetsClient> {
        override val liveValue: HomeWidgetsClient by lazy {
            val publisher = HomeWidgetPublisher(dependency(AppContext))
            HomeWidgetsClient(publish = publisher::schedule)
        }

        override val testValue = HomeWidgetsClient(publish = { _, _ -> })
    }
}

/** Writes the newest list, at most once per [INTERVAL], since a running session changes it constantly. */
private class HomeWidgetPublisher(private val context: Context) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var pending: Pair<String, List<HomeWidgetData.Session>>? = null
    private var job: Job? = null

    @Synchronized
    fun schedule(serverKey: String, sessions: List<HomeWidgetData.Session>) {
        pending = serverKey to sessions
        if (job != null) return
        job = scope.launch {
            while (true) {
                val (key, list) = take() ?: return@launch
                // Whole minutes, so a list that only got older isn't saved and drawn again.
                val now = System.currentTimeMillis() / MINUTE * MINUTE
                HomeWidgetStore.update(context) { it.published(key, list, now) }
                delay(INTERVAL)
            }
        }
    }

    @Synchronized
    private fun take(): Pair<String, List<HomeWidgetData.Session>>? {
        val next = pending
        pending = null
        if (next == null) job = null
        return next
    }

    private companion object {
        val INTERVAL = 2.seconds
        const val MINUTE = 60_000L
    }
}
