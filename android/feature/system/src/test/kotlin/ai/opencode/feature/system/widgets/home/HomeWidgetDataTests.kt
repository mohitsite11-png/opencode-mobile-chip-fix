package ai.opencode.feature.system.widgets.home

import ai.opencode.core.testing.TestIsolationRule
import ai.opencode.feature.system.notifications.PushMessage
import ai.opencode.feature.system.notifications.PushShown
import ai.opencode.feature.system.widgets.home.HomeWidgetData.Session
import ai.opencode.feature.system.widgets.home.HomeWidgetData.Status
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test

/** What the home-screen widgets know after the app's list, a push and a clear. */
class HomeWidgetDataTests {
    @get:Rule val isolation = TestIsolationRule()

    private val permission = HomeWidgetData.Request(
        key = "ref:per_1",
        ref = "ref",
        message = PushMessage(
            version = 1, type = "permission", id = "per_1", time = 5000, sessionID = "ses_a", directory = "/work/shop/", title = "Fix login",
            permission = PushMessage.Permission(requestID = "per_1", replySessionID = "ses_child"),
        ),
    )

    private fun turn(outcome: String) = HomeWidgetData.Request(
        key = "ref:ses_a",
        ref = "ref",
        message = PushMessage(version = 1, type = "turn", id = "ses_a", time = 9000, sessionID = "ses_a", title = "Fix login", turn = PushMessage.Turn(outcome)),
    )

    private fun session(data: HomeWidgetData, id: String = "ses_a"): Session? = data.servers["s"]?.sessions?.firstOrNull { it.id == id }

    @Test fun permissionPushAddsItsSessionAndWaitsForAnAnswer() {
        val data = HomeWidgetData().pushed("s", permission, PushShown.Kind.Permission, now = 6000)
        assertEquals(Session("ses_a", "Fix login", "shop", status = Status.NeedsInput, updatedAt = 5000, statusAt = 6000), session(data))
        assertEquals(listOf(permission), data.servers["s"]?.requests)
        assertNull(data.current)
    }

    @Test fun clearingAnAnsweredRequestLeavesItsSessionWorking() {
        val data = HomeWidgetData().pushed("s", permission, PushShown.Kind.Permission, now = 6000).cleared(setOf("ref:per_1"), now = 7000)
        assertEquals(emptyList<HomeWidgetData.Request>(), data.servers["s"]?.requests)
        assertEquals(Status.Working, session(data)?.status)
        assertEquals(7000L, data.servers["s"]?.workingSeenAt(session(data)!!))
    }

    @Test fun answeringMarksOnlyThatRequestUntilItIsClearedOrFails() {
        val pushed = HomeWidgetData().pushed("s", permission, PushShown.Kind.Permission, now = 6000)
        val answering = pushed.answering("ref:per_1", true)
        assertEquals(listOf(permission.copy(answering = true)), answering.servers["s"]?.requests)
        assertEquals(pushed, answering.answering("ref:per_1", false))
        assertEquals(emptyList<HomeWidgetData.Request>(), answering.cleared(setOf("ref:per_1"), now = 7000).servers["s"]?.requests)
    }

    @Test fun finishedPushIsUnreadUntilItsClear() {
        val finished = HomeWidgetData().pushed("s", turn("succeeded"), PushShown.Kind.Finished, now = 9500)
        assertEquals(Status.Unread, session(finished)?.status)
        assertEquals(emptyList<HomeWidgetData.Request>(), finished.servers["s"]?.requests)
        assertEquals(Status.Idle, session(finished.cleared(setOf("ref:ses_a"), now = 9900))?.status)
    }

    @Test fun appListKeepsARequestOnlyWhileItsSessionWaitsAndAFailedRunStaysFailed() {
        val pushed = HomeWidgetData().pushed("s", permission, PushShown.Kind.Permission, now = 6000)
        val waiting = pushed.published("s", listOf(Session("ses_a", "Fix login", status = Status.NeedsInput)), now = 60_000)
        assertEquals(listOf(permission), waiting.current?.requests)
        assertEquals(60_000L, waiting.current?.syncedAt)
        val answered = waiting.published("s", listOf(Session("ses_a", "Fix login", status = Status.Working)), now = 120_000)
        assertEquals(emptyList<HomeWidgetData.Request>(), answered.current?.requests)

        val failed = answered.pushed("s", turn("failed"), PushShown.Kind.Failed, now = 130_000)
        val listed = failed.published("s", listOf(Session("ses_a", "Fix login", status = Status.Unread)), now = 180_000)
        assertEquals(Status.Failed, session(listed)?.status)
    }

    @Test fun listsWhatNeedsYouFirstThenWorkingThenNewest() {
        val server = HomeWidgetData.Server(
            listOf(
                Session("idle", "", status = Status.Idle, updatedAt = 40),
                Session("working", "", status = Status.Working, updatedAt = 10),
                Session("unread", "", status = Status.Unread, updatedAt = 30),
                Session("waiting", "", status = Status.NeedsInput, updatedAt = 5),
            ),
        )
        assertEquals(listOf("waiting", "working", "idle", "unread"), server.listed.map { it.id })
    }

    @Test fun refreshKeepsWhatItCantSeeAndClearsAFailedRefresh() {
        val listed = HomeWidgetData().published(
            "s",
            listOf(
                Session("ses_a", "Fix login", "shop", badge = 1, status = Status.Unread),
                Session("ses_b", "Ship it", status = Status.Working),
            ),
            now = 60_000,
        )
        val offline = listed.refreshFailed("s", now = 90_000)
        assertEquals(90_000L, offline.current?.refreshFailedAt)
        assertEquals(60_000L, offline.current?.syncedAt)

        val refreshed = offline.refreshed(
            "s",
            listOf(Session("ses_a", "Fix login", "shop"), Session("ses_b", "Ship it"), Session("ses_c", "New one", "shop", status = Status.Working)),
            now = 120_000,
        )
        assertEquals(Session("ses_a", "Fix login", "shop", badge = 1, status = Status.Unread), session(refreshed))
        assertEquals(Status.Idle, session(refreshed, "ses_b")?.status)
        assertEquals(Session("ses_c", "New one", "shop", badge = 1, status = Status.Working), session(refreshed, "ses_c"))
        assertEquals(0L, refreshed.current?.refreshFailedAt)
        assertEquals(120_000L, refreshed.current?.syncedAt)
    }
}
