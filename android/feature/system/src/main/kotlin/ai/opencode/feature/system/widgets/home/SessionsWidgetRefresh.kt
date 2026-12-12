package ai.opencode.feature.system.widgets.home

import ai.opencode.core.dependencies.dependency
import ai.opencode.core.log.AppLog
import ai.opencode.core.sharing.shared
import ai.opencode.feature.system.SessionDirectory
import ai.opencode.feature.system.SystemPublication
import ai.opencode.server.OpenCodeClient
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.ServerSharedKeys
import android.content.Context
import androidx.glance.appwidget.updateAll
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ProcessLifecycleOwner
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.CancellationException
import java.util.concurrent.TimeUnit

/** When the Sessions widget reads the list itself: nothing pushes when a session starts working. */
internal object SessionsRefresh {
    private const val PERIODIC = "home-widget-sessions-refresh"
    private const val NOW = "home-widget-sessions-refresh-now"
    private const val REDRAW = "home-widget-sessions-redraw"

    /** About every half hour while a Sessions widget is placed. */
    fun schedule(context: Context) {
        val request = PeriodicWorkRequestBuilder<SessionsRefreshWorker>(30, TimeUnit.MINUTES)
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .build()
        WorkManager.getInstance(context).enqueueUniquePeriodicWork(PERIODIC, ExistingPeriodicWorkPolicy.KEEP, request)
    }

    /** The header's refresh, with no network constraint so a failure shows. */
    fun now(context: Context) {
        val request = OneTimeWorkRequestBuilder<SessionsRefreshWorker>()
            .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            .build()
        WorkManager.getInstance(context).enqueueUniqueWork(NOW, ExistingWorkPolicy.REPLACE, request)
    }

    /** Draws once more when the newest "working" row goes stale, since a widget can't tick. */
    fun redrawWhenWorkingGoesStale(context: Context) {
        val server = HomeWidgetStore.load(context).current ?: return
        val seen = server.sessions.filter { it.status == HomeWidgetData.Status.Working }.maxOfOrNull { server.workingSeenAt(it) } ?: return
        val delay = seen + SessionsWidget.WORKING_FRESH_MILLIS - System.currentTimeMillis()
        if (delay < 0) return
        val request = OneTimeWorkRequestBuilder<SessionsRedrawWorker>().setInitialDelay(delay + 5_000, TimeUnit.MILLISECONDS).build()
        WorkManager.getInstance(context).enqueueUniqueWork(REDRAW, ExistingWorkPolicy.REPLACE, request)
    }

    fun cancel(context: Context) {
        val manager = WorkManager.getInstance(context)
        manager.cancelUniqueWork(PERIODIC)
        manager.cancelUniqueWork(NOW)
        manager.cancelUniqueWork(REDRAW)
    }
}

/** Reads the current server's sessions into the widgets' data, unless the app is open and publishing its own. */
class SessionsRefreshWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result {
        val context = applicationContext
        if (ProcessLifecycleOwner.get().lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) return Result.success()
        val key = HomeWidgetStore.load(context).currentServerKey ?: return Result.success()
        val servers = shared(ServerSharedKeys.savedServers).value + listOfNotNull(shared(ServerSharedKeys.savedServer).value)
        val server = servers.firstOrNull { SessionDirectory.serverKey(it.persistenceID) == key } ?: return Result.success()
        val sessions = try {
            read(server)
        } catch (cancellation: CancellationException) {
            throw cancellation
        } catch (error: Exception) {
            AppLog.app.error { "Sessions widget couldn’t refresh: ${error::class.java.simpleName}" }
            HomeWidgetStore.update(context) { it.refreshFailed(key, System.currentTimeMillis()) }
            return Result.success()
        }
        // Whole minutes, as the app's list saves them.
        val now = System.currentTimeMillis() / MINUTE * MINUTE
        HomeWidgetStore.update(context) { it.refreshed(key, sessions, now) }
        return Result.success()
    }

    private suspend fun read(server: OpenCodeServer): List<HomeWidgetData.Session> {
        val client = dependency(OpenCodeClient)
        val snapshot = client.homeSnapshot(server)
        val roots = snapshot.sessions.filter { it.parentID == null && !it.isArchived }
        val rootIDs = roots.map { it.id }.toSet()
        val parents = snapshot.activeSessionParents.orEmpty()
        val busy = HashSet<String>()
        for (id in snapshot.activeSessionIDs) {
            var current = id
            val visited = HashSet<String>()
            while (current !in rootIDs && visited.add(current)) current = parents[current] ?: break
            busy += current
        }
        // A session waiting for an answer is still running, so its folder is among the busy ones.
        val directories = roots.filter { it.id in busy }.sortedByDescending { it.updatedAt }.map { it.directory }.distinct().take(8)
        val attention = client.homeAttention(server, roots, directories)
        val projects = snapshot.projects.associateBy { it.id }
        val sessions = roots.map { session ->
            HomeWidgetData.Session(
                id = session.id,
                title = session.title,
                projectName = projects[session.projectID]?.takeIf { it.id != SystemPublication.GLOBAL_PROJECT_ID }?.name,
                status = when (session.id) {
                    in attention -> HomeWidgetData.Status.NeedsInput
                    in busy -> HomeWidgetData.Status.Working
                    else -> HomeWidgetData.Status.Idle
                },
                updatedAt = session.updatedAt.toEpochMilli() / MINUTE * MINUTE,
            )
        }
        return HomeWidgetData.Server(sessions).listed.take(HomeWidgetData.MAXIMUM_SESSIONS)
    }

    private companion object {
        const val MINUTE = 60_000L
    }
}

/** Redraws the Sessions widgets so a "working" row that went stale says so. */
class SessionsRedrawWorker(context: Context, parameters: WorkerParameters) : CoroutineWorker(context, parameters) {
    override suspend fun doWork(): Result {
        SessionsWidget().updateAll(applicationContext)
        return Result.success()
    }
}
