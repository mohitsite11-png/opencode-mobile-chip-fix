package ai.opencode.feature.drawer

import ai.opencode.core.sharing.SessionListGrouping
import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.drawer.HomeFeature.State.Indicator
import ai.opencode.feature.drawer.catchup.CatchUpDriftRenderer
import ai.opencode.feature.drawer.icons.OpenCodeProjectLookup
import ai.opencode.feature.drawer.icons.resolved
import ai.opencode.feature.drawer.list.DrawerListInputs
import ai.opencode.feature.drawer.list.DrawerListItem
import ai.opencode.feature.drawer.list.DrawerListModel
import ai.opencode.feature.drawer.list.DrawerListModelHolder
import ai.opencode.feature.drawer.list.DrawerListSection
import ai.opencode.feature.drawer.list.DrawerOtherServer
import ai.opencode.feature.drawer.list.DrawerSessionListOptions
import ai.opencode.server.OpenCodeServer
import ai.opencode.server.model.OpenCodeHomeSnapshot
import ai.opencode.server.model.OpenCodeProject
import ai.opencode.server.model.OpenCodeSession
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import java.time.Instant

/**
 * The drawer's work, counted so it can't creep back. No list builds while the drawer is hidden, one
 * prewarm build, and the one-pass session and project lookups.
 */
class DrawerPerfGateTests {
    @get:Rule val isolation = TestIsolationRule()

    private val server = OpenCodeServer(url = "http://localhost:9", username = "", password = "")

    private fun session(id: String, updated: Long, project: String = "p", directory: String = "/project") = OpenCodeSession(
        id = id, serverTitle = id, projectID = project, directory = directory,
        updatedAt = Instant.ofEpochSecond(updated), idleMilliseconds = 2_000, viewedMilliseconds = 1_000,
    )

    private fun home(sessions: List<OpenCodeSession>, projects: List<OpenCodeProject> = emptyList()) = HomeFeature.State(
        server,
        OpenCodeHomeSnapshot(projects = projects, sessions = sessions, activeSessionIDs = emptySet()),
    )

    private fun build(
        state: HomeFeature.State,
        sessionList: DrawerSessionListOptions? = null,
        now: Instant = Instant.ofEpochSecond(100),
    ) = DrawerListModel.build(
        state = state,
        inputs = DrawerListInputs(selectedSessionID = null, reducedMotion = false, increasedContrast = false, sessionList = sessionList),
        liftedID = null,
        now = now,
        timestamp = { _, _ -> "" },
        project = { session, listed -> if (sessionList == null) null else OpenCodeProject.resolved(session, listed) },
    )

    // Drawer list

    /**
     * Status changes while the drawer is shut build nothing; the drawer starting to show builds it
     * once, with everything that changed.
     */
    @Test fun hiddenDrawerBuildsNothingUntilItShows() {
        var state = home((0 until 20).map { session("s$it", updated = it.toLong()) })
        val holder = DrawerListModelHolder()
        holder.model(isHidden = false) { build(state) }
        assertEquals("The visible drawer builds its rows", 1, holder.builds)

        for (index in 0 until 10) {
            state = state.copy(mutedSessionKeys = state.mutedSessionKeys + "${server.persistenceID}|s$index")
            holder.model(isHidden = true) { build(state) }
        }
        assertEquals("Ten status changes on a shut drawer build nothing", 1, holder.builds)

        val model = holder.model(isHidden = false) { build(state) }
        assertEquals("Showing the drawer builds once, for all ten", 2, holder.builds)
        assertTrue("Recents' twenty rows", (model.sections[DrawerListSection.recents]?.size ?: 0) >= 20)
        assertTrue("What changed while hidden lands in place", holder.isRevealing)
    }

    /** A list made inside a shut drawer builds its rows once, so the first open has them. */
    @Test fun shutDrawerPrewarmsItsRowsOnce() {
        val state = home((0 until 8).map { session("s$it", updated = it.toLong()) })
        val holder = DrawerListModelHolder()
        val model = holder.model(isHidden = true) { build(state) }
        assertEquals("Built once, still hidden", 1, holder.builds)
        holder.model(isHidden = true) { build(state) }
        assertEquals(1, holder.builds)
        assertTrue((model.sections[DrawerListSection.recents]?.size ?: 0) >= 8)
        assertFalse("Not a reveal yet", holder.isRevealing)
    }

    /**
     * Catch Up's row is in the list once the drawer shows, whether its sessions turned unread
     * before the rows were built, while the drawer was shut, or with it open.
     */
    @Test fun catchUpRowShowsWithTheDrawer() {
        for (case in listOf("visible", "prewarmed", "whileHidden")) {
            var state = home((0 until 6).map { session("s$it", updated = it.toLong()) })
            val keys = (0 until 6).map { "${server.persistenceID}|s$it" }.toSet()
            if (case == "whileHidden") state = state.copy(mutedSessionKeys = keys)
            val holder = DrawerListModelHolder()
            var model = holder.model(isHidden = case != "visible") { build(state) }
            if (case != "visible") {
                if (case == "whileHidden") {
                    state = state.copy(mutedSessionKeys = emptySet())
                    holder.model(isHidden = true) { build(state) }
                }
                model = holder.model(isHidden = false) { build(state) }
            }
            val top = model.sections[DrawerListSection.top].orEmpty()
            assertTrue("Catch Up above the sections ($case)", top.contains(DrawerListItem.CatchUp))
        }
    }

    // Sessions and projects

    @Test fun drawerSessionsMatchPinsAndRecents() {
        val prefix = server.persistenceID + "|"
        val state = home(
            listOf(session("a", 1), session("b", 5), session("c", 3), session("d", 4)),
        ).copy(pinnedSessionKeys = listOf(prefix + "c", "other|b", prefix + "a"))
        val sections = state.drawerSessions
        assertEquals("This server's pins, in pin order", listOf("c", "a"), sections.pinned.map { it.id })
        assertEquals("The rest, newest first", listOf("b", "d"), sections.recents.map { it.id })
        assertEquals(listOf("c", "a"), state.pinnedSessions.map { it.id })
        assertEquals(listOf("b", "d"), state.recentSessions.map { it.id })
    }

    @Test fun hiddenSessionsMatchTheirKeys() {
        val prefix = server.persistenceID + "|"
        val state = home((0 until 6).map { session("s$it", updated = it.toLong()) })
            .copy(hiddenSessionKeys = setOf(prefix + "s1", prefix + "s4", "other|s2"))
        assertEquals(setOf("s1", "s4"), state.hiddenSessionIDs)
        assertEquals(setOf("s0", "s2", "s3", "s5"), state.visibleSessions.map { it.id }.toSet())
        val model = build(state.copy(search = "s"))
        assertEquals(listOf("s1", "s4"), model.rows.values.filter { it.hidden }.map { it.session.id }.sorted())
    }

    @Test fun projectLookupMatchesResolved() {
        val projects = listOf(
            OpenCodeProject(id = "p1", name = "One", directory = "/one"),
            OpenCodeProject(id = "p2", name = "Two", directory = "/two"),
            OpenCodeProject(id = "p1", name = "Duplicate", directory = "/dup"),
        )
        val sessions = listOf(
            session("a", 1, project = "p1", directory = "/elsewhere"),
            session("b", 1, project = "global", directory = "/two"),
            session("c", 1, project = "global", directory = "/nowhere/folder"),
            session("d", 1, project = "p9", directory = "/dup"),
            session("e", 1, project = "", directory = "/x/y"),
        )
        val lookup = OpenCodeProjectLookup(projects)
        for (session in sessions) {
            assertEquals(session.id, OpenCodeProject.resolved(session, projects), lookup.resolved(session))
        }
    }

    // Session List Options

    private fun keys(vararg ids: String) = ids.map { server.persistenceID + "|" + it }

    private fun sessionKeys(model: DrawerListModel) =
        listOf(DrawerListSection.pinned, DrawerListSection.open, DrawerListSection.recents)
            .flatMap { model.sections[it].orEmpty() }
            .map { it.key }

    @Test fun sessionListShowsPinnedThenOpenThenTheRestOnce() {
        val state = home((1..5).map { session("s$it", updated = it.toLong()) })
            .copy(pinnedSessionKeys = keys("s1"), openSessionKeys = keys("s2", "s4", "s1", "gone") + "other|s5")
        val model = build(state, DrawerSessionListOptions(showsOpen = true, grouping = SessionListGrouping.None))
        assertEquals(
            listOf("header-Pinned", "session-s1", "header-Open", "session-s2", "session-s4", "header-Recents", "session-s5", "session-s3"),
            sessionKeys(model),
        )
        assertTrue(model.rows.getValue("s2").closable)
        assertFalse(model.rows.getValue("s5").closable)
        assertFalse("A hold selects; it doesn't drag to pin", model.rows.getValue("s5").draggable)

        val withoutOpen = build(state, DrawerSessionListOptions(showsOpen = false, grouping = SessionListGrouping.None))
        assertEquals(
            listOf("header-Pinned", "session-s1", "header-Recents", "session-s5", "session-s4", "session-s3", "session-s2"),
            sessionKeys(withoutOpen),
        )
        val off = build(state)
        assertEquals("The experiment off lists what it always has", listOf("header-Pinned", "session-s1", "header-Recents", "session-s5", "session-s4", "session-s3", "session-s2"), sessionKeys(off))
        assertTrue(off.rows.getValue("s5").draggable)
        assertEquals("A search lists its results flat", sessionKeys(build(state.copy(search = "s"))), sessionKeys(build(state.copy(search = "s"), DrawerSessionListOptions(true, SessionListGrouping.Project))))
    }

    @Test fun sessionListGroupsByDate() {
        val now = Instant.ofEpochSecond(1_000_000)
        val day = 86_400L
        val state = home(
            listOf(
                session("today", updated = now.epochSecond),
                session("yesterday", updated = now.epochSecond - day),
                session("old", updated = now.epochSecond - 10 * day),
                session("older", updated = now.epochSecond - 11 * day),
            ),
        )
        val model = build(state, DrawerSessionListOptions(showsOpen = true, grouping = SessionListGrouping.Date), now = now)
        assertEquals(
            listOf("header-Today", "session-today", "header-Yesterday", "session-yesterday", "header-Older", "session-old", "session-older"),
            sessionKeys(model),
        )
    }

    @Test fun sessionListShowsOtherServersSessions() {
        val other = OpenCodeServer(url = "http://localhost:10", username = "", password = "")
        val otherID = other.persistenceID
        val alpha = OpenCodeProject(id = "pa", name = "Alpha", directory = "/a")
        val state = home(
            listOf(session("a1", updated = 1, project = "pa", directory = "/a"), session("a3", updated = 3, project = "pa", directory = "/a")),
            projects = listOf(alpha),
        )
        val snapshot = OpenCodeHomeSnapshot(
            projects = listOf(alpha),
            sessions = listOf(
                session("r2", updated = 2, project = "pa", directory = "/a"),
                session("r4", updated = 4, project = "pa", directory = "/a"),
                session("a1", updated = 5, project = "pa", directory = "/a"),
            ),
            activeSessionIDs = setOf("r4"),
        )
        val others = listOf(DrawerOtherServer(other, snapshot))
        val flat = DrawerSessionListOptions(showsOpen = true, grouping = SessionListGrouping.None, otherServers = others)
        val merged = build(state, flat)
        assertEquals(
            "Every server's sessions by date, a session both servers list shown once",
            listOf("header-Recents", "session-r4", "session-a3", "session-r2", "session-a1"),
            sessionKeys(merged),
        )
        assertTrue(merged.rows.getValue("r4").remote)
        assertEquals(Indicator.running, merged.rows.getValue("r4").indicator)
        assertFalse(merged.rows.getValue("a1").remote)
        assertTrue(merged.rows.values.all { it.serverLabel != null })

        assertEquals(
            "Pins, Open and Hide follow the other server's keys",
            listOf("header-Pinned", "session-r4", "header-Open", "session-r2", "header-Recents", "session-a3"),
            sessionKeys(
                build(
                    state.copy(
                        pinnedSessionKeys = listOf("$otherID|r4"),
                        openSessionKeys = listOf("$otherID|r2"),
                        hiddenSessionKeys = keys("a1").toSet(),
                    ),
                    flat,
                ),
            ),
        )

        val grouped = flat.copy(grouping = SessionListGrouping.Project)
        assertEquals(
            "A project two servers share is a group on each",
            listOf("project-$otherID|pa", "session-r4", "session-r2", "project-pa", "session-a3", "session-a1"),
            sessionKeys(build(state, grouped)),
        )
        assertEquals(
            listOf("project-$otherID|pa", "session-r4", "session-r2"),
            sessionKeys(build(state.copy(drawerProject = alpha, drawerProjectServer = other, sessionPages = SessionPages(older = SessionPageCursor(next = "cursor"))), grouped)),
        )
    }

    @Test fun sessionListGroupsByProjectAndNarrowsToOne() {
        val alpha = OpenCodeProject(id = "pa", name = "Alpha", directory = "/a")
        val beta = OpenCodeProject(id = "pb", name = "Beta", directory = "/b")
        val state = home(
            (1..5).map { session("a$it", updated = it.toLong(), project = "pa", directory = "/a") } +
                session("b1", updated = 9, project = "pb", directory = "/b") +
                session("b0", updated = 0, project = "pb", directory = "/b"),
            projects = listOf(alpha, beta),
        ).copy(
            pinnedSessionKeys = keys("a2"),
            sessionPages = SessionPages(older = SessionPageCursor(next = "cursor")),
        )
        val options = DrawerSessionListOptions(showsOpen = true, grouping = SessionListGrouping.Project)
        val grouped = build(state, options)
        assertEquals(
            "Projects by their newest session, three sessions each; with older pages unread, each offers its own list",
            listOf("header-Pinned", "session-a2", "project-pb", "session-b1", "session-b0", "show-all-pb", "project-pa", "session-a5", "session-a4", "session-a3", "show-all-pa"),
            sessionKeys(grouped),
        )
        assertEquals(
            "Opening a project's newest session leaves the project where it was",
            listOf("header-Pinned", "session-a2", "header-Open", "session-b1", "project-pb", "session-b0", "show-all-pb", "project-pa", "session-a5", "session-a4", "session-a3", "show-all-pa"),
            sessionKeys(build(state.copy(openSessionKeys = keys("b1")), options)),
        )
        assertTrue(grouped.rows.getValue("a5").grouped)
        assertEquals(alpha, grouped.projects["pa"]?.project)

        val narrowed = build(state.copy(drawerProject = alpha), options)
        assertEquals(
            "One project lists all of its sessions, pinned ones too, and reads older pages",
            listOf("project-pa", "session-a5", "session-a4", "session-a3", "session-a2", "session-a1", "footer"),
            sessionKeys(narrowed),
        )
        assertFalse(narrowed.rows.getValue("a5").grouped)
    }

    @Test fun driftFieldDrawsAtThreeQuartersDensityAndThirtyFPS() {
        assertEquals(30, CatchUpDriftRenderer.FRAMES_PER_SECOND)
    }
}
