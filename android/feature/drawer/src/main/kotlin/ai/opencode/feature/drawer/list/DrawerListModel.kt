package ai.opencode.feature.drawer.list

import ai.opencode.core.sharing.SessionListGrouping
import ai.opencode.core.strings.localized
import ai.opencode.feature.drawer.DrawerListFooter
import ai.opencode.feature.drawer.HomeFeature
import ai.opencode.feature.drawer.HomeFeature.State.Indicator
import ai.opencode.feature.drawer.R
import ai.opencode.feature.drawer.ServerSwapTarget
import ai.opencode.feature.drawer.ServerSwitchNote
import ai.opencode.feature.drawer.drawerListFooter
import ai.opencode.feature.drawer.drawerSessions
import ai.opencode.feature.drawer.hiddenSessionIDs
import ai.opencode.feature.drawer.placeholderSession
import ai.opencode.feature.drawer.statusSnapshot
import ai.opencode.feature.drawer.style.DrawerSectionHeaderKind
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.friendlyName
import ai.opencode.server.model.OpenCodeHomeSnapshot
import ai.opencode.server.model.OpenCodeProject
import ai.opencode.server.model.OpenCodeSession
import java.time.Instant
import java.time.ZoneId

/*
 * What the drawer's list shows, built from Home's state in one pass. Rows get these values, never a
 * store. Pure: the list view keys a `LazyColumn` by [DrawerListItem.key] and compares
 * [DrawerListRow]s to decide what recomposes.
 *
 * `DrawerTunables` are constants here, so rows read them directly.
 */

enum class DrawerListSection { top, pinned, open, recents }

sealed interface DrawerListItem {
    data object CatchUp : DrawerListItem
    data object WhatsNew : DrawerListItem
    /** Under Catch Up while the server has archived sessions. */
    data object Archived : DrawerListItem
    data class Header(val kind: DrawerSectionHeaderKind) : DrawerListItem
    data class Session(val id: String) : DrawerListItem
    data object Empty : DrawerListItem
    /** Under the last row while more sessions can be read ([DrawerListFooter]). */
    data object Footer : DrawerListItem
    /** Server Flow: a row's place while the server picked answers. */
    data class Ghost(val index: Int) : DrawerListItem
    /** Server Flow: a switch went back on its own. */
    data object ServerNote : DrawerListItem
    /** Session List Options: a project over its sessions, or over the whole list while it shows only that project. */
    data class ProjectHeader(val projectID: String, val isScope: Boolean = false) : DrawerListItem
    /** Session List Options: under a project's first sessions while it has more. */
    data class ShowAll(val projectID: String) : DrawerListItem

    /** A stable `LazyColumn` key. */
    val key: String
        get() = when (this) {
            CatchUp -> "catch-up"
            WhatsNew -> "whats-new"
            Archived -> "archived"
            is Header -> "header-${kind.name}"
            is Session -> "session-$id"
            Empty -> "empty"
            Footer -> "footer"
            is Ghost -> "ghost-$index"
            ServerNote -> "server-note"
            is ProjectHeader -> "project-$projectID"
            is ShowAll -> "show-all-$projectID"
        }
}

/** One session row, compared to decide which rows to recompose. */
data class DrawerListRow(
    val session: OpenCodeSession,
    val isPinnedSection: Boolean,
    val selected: Boolean,
    val indicator: Indicator,
    val muted: Boolean,
    /** Hidden from the list; it shows only while searching. */
    val hidden: Boolean = false,
    val unread: Boolean,
    val isLifted: Boolean,
    val time: String,
    val project: OpenCodeProject?,
    val server: OpenCodeServer,
    val reducedMotion: Boolean,
    val increasedContrast: Boolean,
    /** Whether the row is chosen while the drawer selects rows ([DrawerSelection]); null when it isn't. */
    val checked: Boolean? = null,
    /** A new session whose first message only this phone has; null for a session the server has. */
    val unsent: Unsent? = null,
    /** A hold can drag the row to pin it or move its pin. */
    val draggable: Boolean = true,
    /** Session List Options: the row is in Open, with its close button. */
    val closable: Boolean = false,
    /** Session List Options: the row sits under its project's header, behind the project's rail. */
    val grouped: Boolean = false,
    /** Session List Options: a session of another saved server, which opens by switching to it. */
    val remote: Boolean = false,
    /** Session List Options: the server's name, while the list holds several servers' sessions. */
    val serverLabel: String? = null,
) {
    enum class Unsent { Sending, Failed }

    /** The row's project among every listed server's. */
    val groupID: String? get() = project?.let { if (remote) server.persistenceID + "|" + it.id else it.id }

    /** TalkBack's state for the row. */
    val accessibilityValue: String
        get() {
            val parts = mutableListOf<String>()
            if (isPinnedSection) parts += localized(R.string.drawer_row_pinned_state)
            if (muted) parts += localized(R.string.drawer_row_muted_state)
            if (hidden) parts += localized(R.string.drawer_row_hidden_state)
            if (unsent == Unsent.Failed) parts += localized(R.string.drawer_row_unsent_failed_state)
            if (unsent == Unsent.Sending) parts += localized(R.string.drawer_row_unsent_sending_state)
            val status = when (indicator) {
                Indicator.attention -> localized(R.string.drawer_row_needs_input_state)
                Indicator.running -> if (unsent == null) localized(R.string.drawer_row_working_state) else ""
                Indicator.unread -> localized(R.string.drawer_row_unread_state)
                Indicator.none -> ""
            }
            if (status.isNotEmpty()) parts += status
            if (serverLabel != null) parts += serverLabel
            if (time.isNotEmpty()) parts += time
            return parts.joinToString(", ")
        }
}

/** What the list shows besides its rows. */
data class DrawerListShortcuts(
    val catchUpCount: Int = 0,
    /** Catch Up just finished with nothing left: the finish's identity (`CatchUpFeature.State.finishes`), played once. */
    val catchUpFinish: Int? = null,
    val canMarkAllRead: Boolean = false,
    val showsWhatsNew: Boolean = false,
) {
    val catchUpFinished: Boolean get() = catchUpFinish != null
    val showsCatchUp: Boolean get() = catchUpCount > 0 || catchUpFinished
}

/** The list's view-local inputs beyond Home's state. */
data class DrawerListInputs(
    val selectedSessionID: String?,
    val reducedMotion: Boolean,
    val increasedContrast: Boolean,
    /** Section headers always show. */
    val alwaysShowsHeaders: Boolean = true,
    /** Server Flow: the server the drawer shows, which may still be connecting. */
    val serverSwap: ServerSwapTarget? = null,
    /** The rows chosen in selection mode ([DrawerSelection]). */
    val checkedIDs: Set<String> = emptySet(),
    /** Session List Options, while the experiment is on. */
    val sessionList: DrawerSessionListOptions? = null,
)

data class DrawerSessionListOptions(
    val showsOpen: Boolean,
    val grouping: SessionListGrouping,
    /** The other saved servers the list shows, with the sessions last read from each. */
    val otherServers: List<DrawerOtherServer> = emptyList(),
)

data class DrawerOtherServer(val server: OpenCodeServer, val snapshot: OpenCodeHomeSnapshot)

/** Session List Options: a project over its sessions. [serverLabel] as on [DrawerListRow]. */
data class DrawerProjectGroup(val project: OpenCodeProject, val server: OpenCodeServer, val remote: Boolean, val serverLabel: String?)

data class DrawerListModel(
    val sections: Map<DrawerListSection, List<DrawerListItem>> = emptyMap(),
    val rows: Map<String, DrawerListRow> = emptyMap(),
    val headerFollows: Map<DrawerSectionHeaderKind, Boolean> = emptyMap(),
    val shortcuts: DrawerListShortcuts = DrawerListShortcuts(),
    val archivedCount: Int = 0,
    val serverNote: ServerSwitchNote? = null,
    val search: String = "",
    val footer: DrawerListFooter? = null,
    /** Page answers read: each one checks the footer again. */
    val pagesRead: Int = 0,
    val serverID: String = "",
    val reducedMotion: Boolean = false,
    /** Session List Options: the projects with a header, by [DrawerListRow.groupID]. */
    val projects: Map<String, DrawerProjectGroup> = emptyMap(),
) {
    /** Every item in display order. */
    val items: List<DrawerListItem> get() = order.flatMap { sections[it].orEmpty() }

    companion object {
        val order = listOf(DrawerListSection.top, DrawerListSection.pinned, DrawerListSection.open, DrawerListSection.recents)

        /** Session List Options: the sessions a project shows before Show All. */
        const val projectGroupSize = 3
        const val ghostCount = 5

        /**
         * Home's state as the drawer shows it: shortcuts, then Pinned and Recents with their
         * headers. [project] resolves a row's project. Every row has a project: a session in the
         * home folder or at the server's root gets one derived from its directory, so its tile is
         * stable from the first frame.
         */
        fun build(
            state: HomeFeature.State,
            inputs: DrawerListInputs,
            liftedID: String?,
            now: Instant,
            timestamp: (date: Instant, now: Instant) -> String,
            project: (OpenCodeSession, List<OpenCodeProject>) -> OpenCodeProject?,
        ): DrawerListModel {
            var serverNote: ServerSwitchNote? = null
            val swap = inputs.serverSwap
            if (swap != null) {
                val listed = inputs.sessionList?.otherServers.orEmpty().any { it.server.persistenceID == swap.id }
                if (swap.isConnecting && !listed) {
                    // Ghost rows hold the other server's place until it answers.
                    return DrawerListModel(
                        sections = mapOf(
                            DrawerListSection.top to emptyList(),
                            DrawerListSection.pinned to emptyList(),
                            DrawerListSection.recents to listOf(DrawerListItem.Header(DrawerSectionHeaderKind.Recents)) +
                                (0 until ghostCount).map { DrawerListItem.Ghost(it) },
                        ),
                        headerFollows = mapOf(DrawerSectionHeaderKind.Recents to false),
                        search = state.search,
                        serverID = swap.id,
                        reducedMotion = inputs.reducedMotion,
                    )
                }
                serverNote = state.serverSwitchNote
            }
            val status = state.statusSnapshot()
            val catchUpSessions = state.sessions.filter { status.needsCatchUp(it) }
            val catchUpCount = catchUpSessions.size
            val shortcuts = DrawerListShortcuts(
                catchUpCount = catchUpCount,
                catchUpFinish = if (state.catchUpState.justFinished && catchUpCount == 0) state.catchUpState.finishes else null,
                canMarkAllRead = catchUpSessions.any { status.indicator(it) == Indicator.unread },
                showsWhatsNew = state.showsWhatsNewButton,
            )
            val archivedCount = if (state.search.isEmpty()) state.inboxSidebarStatus.archived.size else 0
            val showsShortcuts = state.search.isEmpty() && (shortcuts.showsCatchUp || shortcuts.showsWhatsNew) || archivedCount > 0

            val top = buildList {
                if (serverNote != null && state.search.isEmpty()) add(DrawerListItem.ServerNote)
                if (state.search.isEmpty()) {
                    add(DrawerListItem.CatchUp)
                    add(DrawerListItem.WhatsNew)
                }
                if (archivedCount > 0) add(DrawerListItem.Archived)
            }

            // One pass for both lists.
            val sessions = state.drawerSessions
            val pinned = sessions.pinned
            val recents = sessions.recents
            val rows = LinkedHashMap<String, DrawerListRow>()
            val headerFollows = HashMap<DrawerSectionHeaderKind, Boolean>()
            val hiddenIDs = state.hiddenSessionIDs

            fun row(session: OpenCodeSession, pinned: Boolean) = DrawerListRow(
                session = session,
                isPinnedSection = pinned,
                selected = inputs.selectedSessionID == session.id,
                indicator = status.indicator(session),
                muted = status.isMuted(session.id),
                hidden = session.id in hiddenIDs,
                unread = status.isUnread(session),
                isLifted = liftedID == session.id,
                time = timestamp(session.updatedAt, now),
                project = project(session, state.projects),
                server = state.server,
                reducedMotion = inputs.reducedMotion,
                increasedContrast = inputs.increasedContrast,
                checked = if (inputs.checkedIDs.isEmpty()) null else session.id in inputs.checkedIDs,
                draggable = inputs.sessionList == null,
            )

            fun header(kind: DrawerSectionHeaderKind, follows: Boolean): List<DrawerListItem> {
                headerFollows[kind] = follows
                return if (inputs.alwaysShowsHeaders || follows) listOf(DrawerListItem.Header(kind)) else emptyList()
            }

            val options = if (state.search.isEmpty()) inputs.sessionList else null
            val scope = if (options != null) state.drawerProject else null
            val scopeServer = state.drawerProjectServer
            val scopeID = if (scope != null && scopeServer != null) scopeServer.persistenceID + "|" + scope.id else scope?.id

            val others = options?.otherServers.orEmpty()
            val remoteRows = LinkedHashMap<String, DrawerListRow>()
            if (others.isNotEmpty()) {
                // A server saved twice lists its sessions once.
                val seen = state.sessions.mapTo(HashSet()) { it.id }
                for (other in others) {
                    val prefix = other.server.persistenceID + "|"
                    for (session in other.snapshot.sessions) {
                        if (session.parentID != null || session.isArchived || prefix + session.id in state.hiddenSessionKeys) continue
                        if (!seen.add(session.id)) continue
                        remoteRows[prefix + session.id] = DrawerListRow(
                            session = session,
                            isPinnedSection = false,
                            selected = false,
                            indicator = if (session.id in other.snapshot.activeSessionIDs) Indicator.running else Indicator.none,
                            muted = false,
                            unread = false,
                            isLifted = false,
                            time = timestamp(session.updatedAt, now),
                            project = project(session, other.snapshot.projects),
                            server = other.server,
                            reducedMotion = inputs.reducedMotion,
                            increasedContrast = inputs.increasedContrast,
                            draggable = false,
                            remote = true,
                        )
                    }
                }
            }
            val serverLabels = HashMap<String, String>()
            fun serverLabel(server: OpenCodeServer): String? =
                if (others.isEmpty()) null else serverLabels.getOrPut(server.persistenceID) { server.friendlyName }

            val pinnedItems = mutableListOf<DrawerListItem>()
            if (scope == null) {
                for (session in pinned) {
                    rows[session.id] = row(session, pinned = true)
                }
                for (key in state.pinnedSessionKeys) {
                    val remote = remoteRows[key] ?: continue
                    rows[remote.session.id] = remote.copy(isPinnedSection = true)
                }
                if (rows.isNotEmpty()) pinnedItems += header(DrawerSectionHeaderKind.Pinned, follows = showsShortcuts)
                for (id in rows.keys) {
                    pinnedItems += DrawerListItem.Session(id)
                }
            }
            // Unsent sessions lead Recents: they wait on you, and the server can't order them.
            val open = if (state.catchUp == null) state.sessionDetail else null
            val unsentRows = mutableListOf<DrawerListRow>()
            for (draft in state.unsentDrafts) {
                val session = draft.placeholderSession
                if (session.id in rows || state.sessions.any { it.id == session.id }) continue
                if (state.search.isNotEmpty() && !session.title.contains(state.search.trim(), ignoreCase = true)) continue
                unsentRows += DrawerListRow(
                    session = session,
                    isPinnedSection = false,
                    selected = open != null && open.session == null && open.outboxDraftID == draft.draftID,
                    indicator = if (draft.isFailed) Indicator.none else Indicator.running,
                    muted = false,
                    unread = false,
                    isLifted = false,
                    time = timestamp(session.updatedAt, now),
                    project = project(session, state.projects),
                    server = state.server,
                    reducedMotion = inputs.reducedMotion,
                    increasedContrast = inputs.increasedContrast,
                    unsent = if (draft.isFailed) DrawerListRow.Unsent.Failed else DrawerListRow.Unsent.Sending,
                )
            }
            val openItems = mutableListOf<DrawerListItem>()
            val recentItems = mutableListOf<DrawerListItem>()
            val projects = HashMap<String, DrawerProjectGroup>()
            if (options != null) {
                if (options.showsOpen && scope == null) {
                    val prefix = state.server.persistenceID + "|"
                    val recentsByID = recents.associateBy { it.id }
                    for (key in state.openSessionKeys) {
                        val found = if (key.startsWith(prefix)) {
                            recentsByID[key.removePrefix(prefix)]?.let { row(it, pinned = false) }
                        } else {
                            remoteRows[key]
                        }
                        if (found == null || found.session.id in rows) continue
                        if (openItems.isEmpty()) openItems += header(DrawerSectionHeaderKind.Open, follows = true)
                        rows[found.session.id] = found.copy(closable = true)
                        openItems += DrawerListItem.Session(found.session.id)
                    }
                }
                val history = mutableListOf<DrawerListRow>()
                history += unsentRows
                val listed = mutableListOf<DrawerListRow>()
                if (scope != null) {
                    val pinnedIDs = pinned.map { it.id }.toHashSet()
                    for (session in pinned + recents) {
                        listed += row(session, pinned = session.id in pinnedIDs)
                    }
                    for ((key, remote) in remoteRows) {
                        listed += remote.copy(isPinnedSection = key in state.pinnedSessionKeys)
                    }
                    listed.sortByDescending { it.session.updatedAt }
                } else {
                    val labelled = options.grouping != SessionListGrouping.Project
                    for (session in recents) {
                        if (session.id !in rows) listed += row(session, pinned = false).copy(serverLabel = if (labelled) serverLabel(state.server) else null)
                    }
                    for (remote in remoteRows.values) {
                        if (remote.session.id !in rows) listed += remote.copy(serverLabel = if (labelled) serverLabel(remote.server) else null)
                    }
                    if (remoteRows.isNotEmpty()) listed.sortByDescending { it.session.updatedAt }
                }
                history += listed
                if (scope != null && scopeID != null) {
                    history.retainAll { it.groupID == scopeID }
                    val server = scopeServer ?: state.server
                    projects[scopeID] = DrawerProjectGroup(scope, server, remote = scopeServer != null, serverLabel = serverLabel(server))
                    recentItems += DrawerListItem.ProjectHeader(scopeID, isScope = true)
                }
                if (scope != null || options.grouping == SessionListGrouping.None) {
                    if (scope == null && history.isNotEmpty()) recentItems += header(DrawerSectionHeaderKind.Recents, follows = true)
                    for (row in history) {
                        rows[row.session.id] = row
                        recentItems += DrawerListItem.Session(row.session.id)
                    }
                } else if (options.grouping == SessionListGrouping.Date) {
                    val zone = ZoneId.systemDefault()
                    val today = now.atZone(zone).toLocalDate()
                    var shown: DrawerSectionHeaderKind? = null
                    for (row in history) {
                        val day = row.session.updatedAt.atZone(zone).toLocalDate()
                        val kind = when {
                            row.unsent != null || !day.isBefore(today) -> DrawerSectionHeaderKind.Today
                            day == today.minusDays(1) -> DrawerSectionHeaderKind.Yesterday
                            else -> DrawerSectionHeaderKind.Older
                        }
                        if (kind != shown) recentItems += header(kind, follows = true)
                        shown = kind
                        rows[row.session.id] = row
                        recentItems += DrawerListItem.Session(row.session.id)
                    }
                } else {
                    val groups = LinkedHashMap<String, MutableList<DrawerListRow>>()
                    for (row in unsentRows + (rows.values + history).sortedByDescending { it.session.updatedAt }) {
                        val project = row.project ?: continue
                        val groupID = row.groupID ?: continue
                        if (groupID !in projects) projects[groupID] = DrawerProjectGroup(project, row.server, row.remote, serverLabel(row.server))
                        groups.getOrPut(groupID) { mutableListOf() }
                    }
                    for (row in history) {
                        groups[row.groupID]?.add(row)
                    }
                    for ((groupID, group) in groups) {
                        if (group.isEmpty()) continue
                        recentItems += DrawerListItem.ProjectHeader(groupID)
                        for (row in group.take(projectGroupSize)) {
                            rows[row.session.id] = row.copy(grouped = true)
                            recentItems += DrawerListItem.Session(row.session.id)
                        }
                        val unread = !group.first().remote && state.sessionPages.older.next != null
                        if (group.size > projectGroupSize || unread) recentItems += DrawerListItem.ShowAll(groupID)
                    }
                }
                val isEmpty = if (scope != null) history.isEmpty() else rows.isEmpty()
                if (isEmpty && state.hasConnected && state.drawerListFooter == null) recentItems += DrawerListItem.Empty
            } else if (recents.isNotEmpty() || unsentRows.isNotEmpty()) {
                recentItems += header(DrawerSectionHeaderKind.Recents, follows = pinned.isNotEmpty() || showsShortcuts)
                for (unsent in unsentRows) {
                    rows[unsent.session.id] = unsent
                    recentItems += DrawerListItem.Session(unsent.session.id)
                }
                for (session in recents) {
                    if (session.id in rows) continue
                    rows[session.id] = row(session, pinned = false)
                    recentItems += DrawerListItem.Session(session.id)
                }
            } else if (pinned.isEmpty() && (state.search.isNotEmpty() || state.hasConnected) && state.drawerListFooter == null) {
                recentItems += DrawerListItem.Empty
            }
            // Older pages are read from a project's own list, not from its three rows here, and only this server's.
            val groupsProjects = options?.grouping == SessionListGrouping.Project && scope == null
            val footer = if (groupsProjects || scope != null && scopeServer != null) null else state.drawerListFooter
            if (footer != null) recentItems += DrawerListItem.Footer
            return DrawerListModel(
                sections = mapOf(
                    DrawerListSection.top to top,
                    DrawerListSection.pinned to pinnedItems,
                    DrawerListSection.open to openItems,
                    DrawerListSection.recents to recentItems,
                ),
                rows = rows,
                headerFollows = headerFollows,
                shortcuts = shortcuts,
                archivedCount = archivedCount,
                serverNote = serverNote,
                search = state.search,
                footer = footer,
                pagesRead = if (footer != null) state.sessionPages.pagesRead else 0,
                serverID = swap?.id ?: state.server.persistenceID,
                reducedMotion = inputs.reducedMotion,
                projects = projects,
            )
        }
    }
}
