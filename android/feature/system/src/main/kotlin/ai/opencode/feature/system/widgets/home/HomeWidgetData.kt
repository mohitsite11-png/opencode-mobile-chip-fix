package ai.opencode.feature.system.widgets.home

import ai.opencode.feature.system.notifications.PushMessage
import ai.opencode.feature.system.notifications.PushShown
import ai.opencode.server.model.ProjectMark
import kotlinx.serialization.Serializable

/**
 * What the home-screen widgets draw: each server's sessions with their status, and the requests
 * waiting for an answer. Home writes it while the app is open and push messages write it when it
 * isn't; widgets only read it. Never credentials or server addresses.
 */
@Serializable
data class HomeWidgetData(
    val version: Int = CURRENT_VERSION,
    /** The server the app last showed, which is the one widgets draw. */
    val currentServerKey: String? = null,
    val servers: Map<String, Server> = emptyMap(),
) {
    @Serializable
    enum class Status { NeedsInput, Working, Unread, Failed, Idle }

    @Serializable
    data class Session(
        val id: String,
        val title: String,
        val projectName: String? = null,
        /** The project badge's fill as ARGB; null draws the default grey. */
        val badge: Int? = null,
        val status: Status = Status.Idle,
        /** Epoch milliseconds of its last activity. */
        val updatedAt: Long = 0,
        /** Epoch milliseconds when a push last set [status]; 0 when the app's list did. */
        val statusAt: Long = 0,
        /** The finished or failed push behind [status], which a clear names. */
        val pushKey: String? = null,
        /** Where a new session in its project starts; null when the app's list didn't say. */
        val projectID: String? = null,
    ) {
        val projectInitial: String? get() = projectName?.let(ProjectMark::initial)
    }

    /** A permission or question push still waiting for an answer. */
    @Serializable
    data class Request(
        /** The notification's key, which a clear names. */
        val key: String,
        /** The server's push ref, which a reply is sent through. */
        val ref: String,
        val message: PushMessage,
        /** A widget button was tapped and its reply hasn't been sent or failed yet. */
        val answering: Boolean = false,
    )

    @Serializable
    data class Server(
        val sessions: List<Session> = emptyList(),
        /** Oldest first. */
        val requests: List<Request> = emptyList(),
        /** Epoch milliseconds when the app last had this list live from the server. */
        val syncedAt: Long = 0,
        /** Epoch milliseconds when the Sessions widget last couldn't read the list; 0 once it is live again. */
        val refreshFailedAt: Long = 0,
    ) {
        /** Needs you first, then working, then the rest, each newest first. */
        val listed: List<Session>
            get() = sessions.sortedWith(compareBy<Session> { rank(it.status) }.thenByDescending { it.updatedAt })

        /** When [session] was last known to be working, for telling a live row from a stale one. */
        fun workingSeenAt(session: Session): Long = maxOf(syncedAt, session.statusAt)
    }

    val current: Server? get() = currentServerKey?.let { servers[it] }

    /** The app's list for a server, which becomes the current one. A request stays only while the app agrees its session is waiting. */
    fun published(key: String, sessions: List<Session>, now: Long): HomeWidgetData {
        val old = servers[key] ?: Server()
        val before = old.sessions.associateBy { it.id }
        val merged = sessions.map { session ->
            val was = before[session.id]
            // The app's list can't tell a failed run from a finished one.
            if (was?.status == Status.Failed && session.status == Status.Unread) session.copy(status = Status.Failed, pushKey = was.pushKey) else session
        }
        val waiting = merged.filter { it.status == Status.NeedsInput }.map { it.id }.toSet()
        val server = Server(merged, old.requests.filter { it.message.sessionID in waiting }, now)
        return copy(currentServerKey = key, servers = servers + (key to server))
    }

    /**
     * The list as the Sessions widget read it from the server, which can't say what was read: a session
     * still idle keeps a saved Unread or Failed status, and badge colours come from the saved list.
     */
    fun refreshed(key: String, sessions: List<Session>, now: Long): HomeWidgetData {
        val saved = servers[key]?.sessions.orEmpty()
        val byID = saved.associateBy { it.id }
        val byProject = saved.filter { it.projectName != null }.associateBy { it.projectName }
        val merged = sessions.map { session ->
            val was = byID[session.id]
            val badge = was ?: byProject[session.projectName]
            val colored = session.copy(badge = badge?.badge)
            val kept = was?.status == Status.Unread || was?.status == Status.Failed
            if (was != null && kept && session.status == Status.Idle) {
                colored.copy(status = was.status, statusAt = was.statusAt, pushKey = was.pushKey)
            } else {
                colored
            }
        }
        return published(key, merged, now)
    }

    fun refreshFailed(key: String, now: Long): HomeWidgetData {
        val server = servers[key] ?: return this
        return copy(servers = servers + (key to server.copy(refreshFailedAt = now)))
    }

    /** A permission, question, finished or failed push. */
    fun pushed(key: String, request: Request, kind: PushShown.Kind, now: Long): HomeWidgetData {
        val message = request.message
        val sessionID = message.sessionID ?: return this
        val status = when (kind) {
            PushShown.Kind.Permission, PushShown.Kind.Question -> Status.NeedsInput
            PushShown.Kind.Finished -> Status.Unread
            PushShown.Kind.Failed -> Status.Failed
            PushShown.Kind.Other -> return this
        }
        val server = servers[key] ?: Server()
        val known = server.sessions.firstOrNull { it.id == sessionID } ?: Session(
            id = sessionID,
            title = message.title.orEmpty(),
            projectName = message.directory?.let(ProjectMark::folderName)?.takeIf { it.isNotEmpty() },
        )
        val session = known.copy(
            status = status,
            updatedAt = maxOf(known.updatedAt, message.time),
            statusAt = now,
            pushKey = request.key.takeIf { status != Status.NeedsInput },
        )
        val requests = if (status == Status.NeedsInput) server.requests.filter { it.key != request.key } + request else server.requests
        val next = server.copy(sessions = listOf(session) + server.sessions.filter { it.id != sessionID }, requests = requests)
        return copy(servers = servers + (key to next))
    }

    /** Notifications answered, read or replaced somewhere else. */
    fun cleared(keys: Set<String>, now: Long): HomeWidgetData = copy(
        servers = servers.mapValues { (_, server) ->
            val requests = server.requests.filter { it.key !in keys }
            val waiting = requests.mapNotNull { it.message.sessionID }.toSet()
            val answered = server.requests.filter { it.key in keys }.mapNotNull { it.message.sessionID }.toSet() - waiting
            val sessions = server.sessions.map { session ->
                when {
                    session.id in answered && session.status == Status.NeedsInput -> session.copy(status = Status.Working, statusAt = now)
                    session.pushKey != null && session.pushKey in keys -> session.copy(status = Status.Idle, statusAt = now, pushKey = null)
                    else -> session
                }
            }
            server.copy(sessions = sessions, requests = requests)
        },
    )

    /** Marks the request with [key] as being answered, or not any more. */
    fun answering(key: String, on: Boolean): HomeWidgetData = copy(
        servers = servers.mapValues { (_, server) ->
            server.copy(requests = server.requests.map { if (it.key == key) it.copy(answering = on) else it })
        },
    )

    fun removeServer(key: String): HomeWidgetData =
        copy(currentServerKey = if (currentServerKey == key) null else currentServerKey, servers = servers - key)

    companion object {
        const val CURRENT_VERSION = 1
        /** Sessions kept per server; the tallest widget shows far fewer. */
        const val MAXIMUM_SESSIONS = 30

        fun rank(status: Status): Int = when (status) {
            Status.NeedsInput -> 0
            Status.Working -> 1
            Status.Unread, Status.Failed, Status.Idle -> 2
        }
    }
}
