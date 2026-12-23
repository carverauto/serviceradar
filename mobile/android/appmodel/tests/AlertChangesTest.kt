package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.explore.AlertAction
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What becomes of changes and of rounds that meet something else. The usual ways are in the shared scenarios. */
@OptIn(ExperimentalCoroutinesApi::class)
class AlertChangesTest {
    private val host = FakeInstallation("host01.example.com").apply {
        permissions = listOf("observability.alerts.view", "observability.alerts.manage")
        features = """{"id":"devices","available":true,"reason":null}"""
    }
    private val acknowledged = mutableListOf<String>()

    /** The status that the queries have, which is not that of the actions. */
    private var status = "pending"

    private fun alert(id: String, status: String) = """{"id":"$id","title":"Alert $id","severity":"critical",
        "status":"$status","triggered_at":"1970-01-01T00:00:00Z"}"""

    private fun answer(path: String, request: HttpRequest): HttpResponse {
        if (path != "/api/query") {
            val id = path.substringAfter("/alerts/").substringBefore("/")
            acknowledged += id
            return host.json(200, """{"applied":true,"alert":${alert(id, "acknowledged")}}""")
        }
        val rows =
            if ("in:alerts" in checkNotNull(request.body).decodeToString()) {
                listOf("a-1", "a-2").map { alert(it, status) }
            } else {
                emptyList()
            }
        return host.json(200, """{"results":$rows,"pagination":{"next_cursor":null}}""")
    }

    private fun TestScope.phoneOnHome(): Phone {
        host.explore = ::answer
        val phone = Phone(this, FakeInternet(host))
        phone.app.start()
        phone.settle()
        phone.signInTo(host)
        val screens = phone.screens
        backgroundScope.launch { screens.monitor.watch(Tab.HOME) }
        // Nothing waits for what is in the background, so it has to begin before the phone settles.
        runCurrent()
        phone.settle()
        return phone
    }

    private val Phone.screens: Screens
        get() = (state as AppState.Ready).screens

    private val Phone.openStatus: List<String?>
        get() = screens.monitor.state.value.open?.alerts.orEmpty().map { it.status }

    @Test
    fun whoLeavesTheAppHasAcknowledgedAlthoughItIsLocked() = runTest {
        val phone = phoneOnHome()
        phone.app.lock.change(LockDelay.AT_ONCE)
        phone.settle()
        val screens = phone.screens
        screens.alerts.acknowledge(checkNotNull(screens.monitor.state.value.open).alerts)
        advanceTimeBy(2_000)
        assertEquals(emptyList<String>(), acknowledged)
        phone.app.leftScreen()
        assertNull(screens.alerts.undo.value)
        advanceTimeBy(5_000)
        assertEquals(AppLock.State.AWAY, phone.app.lock.state.value)
        assertEquals(listOf("a-1", "a-2"), acknowledged)
    }

    /** Signing out is in a shared scenario. */
    @Test
    fun whoRemovesTheInstallationHasAcknowledged() = runTest {
        leaveWhileAlertsWait { phone -> phone.app.remove((phone.state as AppState.Ready).installation.id) }
        // The server takes nothing any more once the session has ended.
        val last = host.paths.indexOfLast { it.endsWith("/acknowledge") }
        assertTrue(host.paths.indexOf("/oauth/revoke") > last)
    }

    @Test
    fun whoAddsAnotherInstallationHasAcknowledged() = runTest {
        leaveWhileAlertsWait { it.app.addInstallation() }
    }

    private fun TestScope.leaveWhileAlertsWait(leave: (Phone) -> Unit) {
        val phone = phoneOnHome()
        val screens = phone.screens
        screens.alerts.acknowledge(checkNotNull(screens.monitor.state.value.open).alerts)
        advanceTimeBy(2_000)
        assertEquals(emptyList<String>(), acknowledged)
        leave(phone)
        phone.settle()
        assertEquals(listOf("a-1", "a-2"), acknowledged)
    }

    @Test
    fun anOlderAnswerDoesNotTakeAnAcknowledgementBack() = runTest {
        val phone = phoneOnHome()
        val screens = phone.screens
        // The server reads the alerts before it changes one, and its answer comes later.
        screens.monitor.refresh(Tab.HOME)
        screens.alerts.change("a-1", "Alert a-1", AlertAction.Acknowledge)
        phone.settle()
        assertEquals(listOf("acknowledged", "pending"), phone.openStatus)
        // The next answer knows more.
        status = "acknowledged"
        screens.monitor.refresh(Tab.HOME)
        phone.settle()
        assertEquals(listOf("acknowledged", "acknowledged"), phone.openStatus)
    }

    @Test
    fun aBusyServerIsLeftAloneForAsLongAsItSays() = runTest {
        val phone = phoneOnHome()
        host.retryAfterSeconds = 600
        host.explore = { _, _ -> host.json(503, "{}") }
        advanceTimeBy(70_000)
        assertTrue(phone.screens.monitor.state.value.failure != null)
        val sent = host.paths.size
        advanceTimeBy(500_000)
        assertEquals(sent, host.paths.size)
        advanceTimeBy(120_000)
        assertTrue(host.paths.size > sent)
    }
}
