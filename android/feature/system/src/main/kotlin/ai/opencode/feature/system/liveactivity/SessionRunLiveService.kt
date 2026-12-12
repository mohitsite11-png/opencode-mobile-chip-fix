package ai.opencode.feature.system.liveactivity

import ai.opencode.core.dependencies.Clock
import ai.opencode.core.dependencies.DateClient
import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.core.sharing.shared
import ai.opencode.feature.system.SessionDirectory
import ai.opencode.feature.system.liveactivity.SessionActivityAttributes.ContentState
import ai.opencode.feature.system.liveactivity.SessionActivityAttributes.ContentState.Phase
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.ServerSharedKeys
import ai.opencode.server.model.OpenCodeSession
import ai.opencode.server.model.OpenCodeTranscriptItem
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import androidx.core.app.NotificationManagerCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.time.Instant
import kotlin.time.Duration
import kotlin.time.Duration.Companion.minutes
import kotlin.time.Duration.Companion.seconds

/**
 * Keeps the run's live activity current while the app is away.
 *
 * The app's stream stops when it leaves the foreground, so without this the activity kept its last
 * frame: a finished run still read Working, a run that stopped to ask never read Input, and another
 * chat starting a run never took the activity over. This service asks the server instead, every few
 * seconds, for as long as one run is on show.
 *
 * The notification is the service's own foreground notification: the same one the app posts while
 * it's on screen, so the chip looks the same from either side.
 */
class SessionRunLiveService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var poll: Job? = null
    private var activity: SessionActivityAttributes? = null
    private var shown: ContentState? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopPolling()
            stopSelf()
            return START_NOT_STICKY
        }
        val serverKey = intent?.getStringExtra(EXTRA_SERVER) ?: return START_NOT_STICKY
        val sessionID = intent?.getStringExtra(EXTRA_SESSION) ?: return START_NOT_STICKY
        val title = intent.getStringExtra(EXTRA_TITLE).orEmpty()
        val startedAt = Instant.ofEpochMilli(intent.getLongExtra(EXTRA_STARTED, System.currentTimeMillis()))
        val attributes = SessionActivityAttributes(serverKey = serverKey, sessionID = sessionID)
        val content = ContentState(title = title, phase = Phase.working, startedAt = startedAt)
        activity = attributes
        shown = content
        if (!promote(attributes, content)) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (poll == null) poll = scope.launch { run(attributes, content) }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        stopPolling()
        scope.cancel()
        super.onDestroy()
    }

    private fun stopPolling() {
        poll?.cancel()
        poll = null
    }

    /**
     * Follows the run: its own chat while it's running, then whichever other chat is, and only once
     * nothing runs anywhere does it end as Done. A chat that is idle changes nothing, so leaving a
     * run's chat for one with no work keeps that run on show.
     */
    private suspend fun run(start: SessionActivityAttributes, first: ContentState) {
        val clock = dependency(Clock)
        val date = dependency(DateClient)
        var attributes = start
        var content = first
        var sawRun = false
        var idlePolls = 0
        var misses = 0
        val deadline = clock.now() + MAX_LIFETIME

        while (currentCoroutineContext().isActive) {
            delay(POLL.inWholeMilliseconds)
            if (clock.now() > deadline) break
            val server = resolve(attributes.serverKey)
            if (server == null) {
                if (++misses > MISSES_ALLOWED) break else continue
            }
            val running = active(server, attributes.sessionID)
            if (running == null) {
                if (++misses > MISSES_ALLOWED) break else continue
            }
            misses = 0
            if (running == true) {
                sawRun = true
                idlePolls = 0
                if (content.phase != Phase.working) content = content.copy(phase = Phase.working, step = null, preview = null)
                show(attributes, content)
                continue
            }
            // Nothing in this chat: a send may still be on its way to the server.
            if (!sawRun) {
                if (++idlePolls < GRACE_POLLS) {
                    show(attributes, content)
                    continue
                }
                sawRun = true
            }
            // Another chat running takes the activity over; one with nothing going on doesn't.
            val elsewhere = busyElsewhere(server, attributes.sessionID)
            if (elsewhere != null) {
                attributes = SessionActivityAttributes(serverKey = attributes.serverKey, sessionID = elsewhere.id)
                content = ContentState(title = elsewhere.title, phase = Phase.working, startedAt = date.now())
                show(attributes, content)
                continue
            }
            if (waiting(server, attributes.sessionID)) {
                content = content.copy(phase = Phase.needsInput, step = null, preview = null)
                show(attributes, content)
                continue
            }
            content = content.copy(phase = Phase.done, step = null, preview = preview(server, attributes.sessionID))
            show(attributes, content)
            delay(SETTLED_LINGER)
            finish(attributes, content)
            stopSelf()
            return
        }
        finish(attributes, content)
        stopSelf()
    }

    private suspend fun active(server: OpenCodeServer, sessionID: String): Boolean? = try {
        dependency(OpenCodeClient).isSessionActive(server, sessionID)
    } catch (e: CancellationException) {
        throw e
    } catch (error: Throwable) {
        AppLog.app.debug { "session_activity_poll_failed reason=${error::class.java.simpleName}" }
        null
    }

    /** A chat with a run going, newest first, other than the one already on show. */
    private suspend fun busyElsewhere(server: OpenCodeServer, shown: String): OpenCodeSession? = try {
        val snapshot = dependency(OpenCodeClient).homeSnapshot(server)
        val active = snapshot.activeSessionIDs - shown
        snapshot.sessions.firstOrNull { it.id in active }
    } catch (e: CancellationException) {
        throw e
    } catch (_: Throwable) {
        null
    }

    /** The agent stopped to ask: a permission request or a form waits in the chat's folder. */
    private suspend fun waiting(server: OpenCodeServer, sessionID: String): Boolean = try {
        val client = dependency(OpenCodeClient)
        val session = client.getSession(server, sessionID)
        val pending = client.familyPendingRequests(server, listOf(sessionID), session.directory)
        pending.permissions.isNotEmpty() || pending.forms.isNotEmpty()
    } catch (e: CancellationException) {
        throw e
    } catch (_: Throwable) {
        false
    }

    /** The reply's opening line, as the Done preview shows it. */
    private suspend fun preview(server: OpenCodeServer, sessionID: String): String? = try {
        openingLine(dependency(OpenCodeClient).transcript(server, sessionID, SessionLiveActivity.SETTLED_READ_LIMIT))
    } catch (e: CancellationException) {
        throw e
    } catch (_: Throwable) {
        null
    }

    private fun openingLine(items: List<OpenCodeTranscriptItem>): String? {
        val reply = items.asReversed().firstOrNull { it is OpenCodeTranscriptItem.AssistantMarkdown } as? OpenCodeTranscriptItem.AssistantMarkdown
        val line = reply?.text?.lineSequence()?.map { it.trim() }?.firstOrNull { it.isNotEmpty() } ?: return null
        val text = line.split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
        if (text.length <= SessionLiveActivity.PREVIEW_LENGTH) return text
        return text.take(SessionLiveActivity.PREVIEW_LENGTH - 1).trim(' ') + "…"
    }

    /** The saved server this run belongs to. */
    private fun resolve(serverKey: String): OpenCodeServer? {
        val saved = shared(ServerSharedKeys.savedServers).value + listOfNotNull(shared(ServerSharedKeys.savedServer).value)
        return saved.firstOrNull { SessionDirectory.serverKey(it.persistenceID) == serverKey } ?: saved.firstOrNull()
    }

    private fun promote(attributes: SessionActivityAttributes, content: ContentState): Boolean = try {
        startForeground(
            SessionRunLiveActivity.NOTIFICATION_ID,
            SessionRunLiveActivity.notification(this, ACTIVITY_ID, attributes, content, FOREGROUND_TIMEOUT),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
        )
        true
    } catch (error: Exception) {
        // Notifications off, or the app may not hold a foreground service right now.
        AppLog.app.info { "session_activity_missing reason=${error::class.java.simpleName}" }
        false
    }

    private fun show(attributes: SessionActivityAttributes, content: ContentState) {
        if (attributes == activity && content == shown) return
        activity = attributes
        shown = content
        promote(attributes, content)
    }

    @Suppress("DEPRECATION")
    private fun finish(attributes: SessionActivityAttributes, content: ContentState) {
        val notification = SessionRunLiveActivity.notification(this, ACTIVITY_ID, attributes, content, SETTLED_LINGER, ended = true)
        runCatching { NotificationManagerCompat.from(this).notify(SessionRunLiveActivity.NOTIFICATION_ID, notification) }
        runCatching { stopForeground(STOP_FOREGROUND_DETACH) }
        AppLog.app.info { "session_activity_service_ended phase=${content.phase.rawValue}" }
    }

    companion object {
        private const val ACTION_STOP = "ai.opencode.feature.system.SESSION_ACTIVITY_STOP"
        private const val EXTRA_SERVER = "server"
        private const val EXTRA_SESSION = "session"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_STARTED = "started"
        private const val ACTIVITY_ID = "service"

        /** Slow enough to spare the battery, quick enough that a finished run never reads Working. */
        private val POLL: Duration = 3.seconds
        /** How long a send may take to start its run before it counts as never having started. */
        private const val GRACE_POLLS = 4
        private const val MISSES_ALLOWED = 4
        private val SETTLED_LINGER: Duration = 4.minutes
        private val FOREGROUND_TIMEOUT: Duration = 90.minutes
        private val MAX_LIFETIME: Duration = 90.minutes

        /** Follows the run while the app is away. */
        fun start(context: Context, attributes: SessionActivityAttributes, content: ContentState) {
            val intent = Intent(context, SessionRunLiveService::class.java)
                .putExtra(EXTRA_SERVER, attributes.serverKey)
                .putExtra(EXTRA_SESSION, attributes.sessionID)
                .putExtra(EXTRA_TITLE, content.title)
                .putExtra(EXTRA_STARTED, content.startedAt.toEpochMilli())
            runCatching { context.startForegroundService(intent) }
        }

        /** The app is on screen again: it follows the run itself. */
        fun stop(context: Context) {
            runCatching { context.stopService(Intent(context, SessionRunLiveService::class.java)) }
        }

        /** Starts and stops the service as the app comes and goes, for the run [current] names. */
        fun observe(context: Context, current: () -> Pair<SessionActivityAttributes, ContentState>?) {
            val lifecycle = ProcessLifecycleOwner.get().lifecycle
            lifecycle.addObserver(object : DefaultLifecycleObserver {
                override fun onStop(owner: LifecycleOwner) {
                    val (attributes, content) = current() ?: return
                    if (content.phase.isSettled) return
                    start(context, attributes, content)
                }

                override fun onStart(owner: LifecycleOwner) {
                    stop(context)
                }
            })
        }
    }
}
