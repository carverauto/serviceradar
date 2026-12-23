package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.EditorScreen
import com.serviceradar.mobile.appmodel.screens.ListScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.PartState
import java.time.ZoneOffset
import java.util.Locale
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The way between lists, editor and alerts, and what becomes of an action on an alert. */
@OptIn(ExperimentalCoroutinesApi::class)
class ExploreScreensTest {
    private val host = FakeInstallation("host01.example.com")
    private val formats = Formats(ZoneOffset.UTC, Locale.US)
    private val actions = mutableListOf<String>()
    private var status = "pending"

    private fun answer(path: String, request: HttpRequest): HttpResponse {
        val alert = """"id":"a-1","title":"Disk full","status":"$status""""
        if (path == "/api/query") {
            val row = "{$alert,\"metric_name\":\"disk\"}"
            return host.json(200, """{"results":[$row],"pagination":{"next_cursor":null}}""")
        }
        actions += path.substringAfter("/alerts/")
        status = "acknowledged"
        return host.json(200, """{"applied":true,"alert":{"id":"a-1","title":"Disk full","status":"$status"}}""")
    }

    private fun TestScope.signedInPhone(): Phone {
        host.explore = ::answer
        val phone = Phone(this, FakeInternet(host))
        phone.app.start()
        phone.settle()
        phone.signInTo(host)
        return phone
    }

    private val Phone.screens: Screens
        get() = (state as AppState.Ready).screens

    private fun Phone.path(tab: Tab): List<Screen> = screens.paths.value.getValue(tab)

    private fun TestScope.look(screen: Screen) {
        val visible = launch { screen.whileShown() }
        advanceTimeBy(5_000)
        visible.cancel()
    }

    /** A word for each screen of the tab, and the query of a list. */
    private fun Phone.way(tab: Tab) = path(tab).map { screen ->
        when (screen) {
            is ListScreen -> screen.state.value.text
            else -> checkNotNull(screen::class.simpleName)
        }
    }

    private fun Phone.run(tab: Tab, text: String) {
        (path(tab).last() as EditorScreen).edit(text, text.length)
        screens.run(tab)
    }

    @Test
    fun theAnswerTakesThePlaceOfTheListItCameFrom() = runTest {
        val phone = signedInPhone()
        val screens = phone.screens
        screens.openList(Tab.EXPLORE, ExploreList.LOGS, "in:logs a:1")
        screens.openList(Tab.EXPLORE, ExploreList.LOGS, "in:logs a:1")
        screens.openEditor(Tab.EXPLORE, "in:logs a:1")
        phone.run(Tab.EXPLORE, "in:events b:2")
        assertEquals(listOf("ExploreScreen", "in:events b:2"), phone.way(Tab.EXPLORE))

        // Rows that are not of a list keep the editor, and lead back to it.
        screens.openEditor(Tab.EXPLORE, "in:events b:2")
        phone.run(Tab.EXPLORE, "in:events stats:count()")
        val withResult = listOf("ExploreScreen", "in:events b:2", "EditorScreen", "ResultScreen")
        assertEquals(withResult, phone.way(Tab.EXPLORE))
        screens.openEditor(Tab.EXPLORE, "in:events stats:count()")
        assertEquals(withResult.dropLast(1), phone.way(Tab.EXPLORE))
    }

    @Test
    fun theDevicesTabAlwaysStartsWithDevices() = runTest {
        val phone = signedInPhone()
        val screens = phone.screens
        screens.openEditor(Tab.DEVICES, "in:devices")
        phone.run(Tab.DEVICES, "in:devices a:1")
        assertEquals(listOf("in:devices a:1"), phone.way(Tab.DEVICES))
        screens.openEditor(Tab.DEVICES, "in:devices")
        phone.run(Tab.DEVICES, "in:logs")
        assertEquals("in:devices a:1", phone.way(Tab.DEVICES).first())
        assertEquals("in:logs", phone.way(Tab.DEVICES).last())
    }

    @Test
    fun aTextThatSearchesNothingStaysInTheEditor() = runTest {
        val phone = signedInPhone()
        phone.screens.openQuery(Tab.EXPLORE, "in:")
        phone.screens.run(Tab.EXPLORE)
        val editor = phone.path(Tab.EXPLORE).last() as EditorScreen
        assertEquals("Start with what to search, for example in:logs.", editor.state.value.problem)
        editor.edit("in:logs", 7)
        assertNull(editor.state.value.problem)
    }

    /** What the screens do by themselves goes on, such as a search that starts a moment after the last letter. */
    @Test
    fun theScreensSendNothingWhileTheAppIsLocked() = runTest {
        val phone = signedInPhone()
        phone.app.lock.change(LockDelay.AT_ONCE)
        phone.settle()
        val screens = phone.screens
        screens.openList(Tab.DEVICES, ExploreList.LOGS)
        val logs = phone.path(Tab.DEVICES).last() as ListScreen
        screens.openAlert(Tab.HOME, "a-1", "Disk full")
        screens.openEditor(Tab.EXPLORE)
        for (screen in listOf(logs, phone.path(Tab.HOME).last())) backgroundScope.launch { screen.whileShown() }
        advanceTimeBy(5_000)

        logs.search("login")
        screens.alerts.change("a-1", "Disk full", AlertAction.Acknowledge)
        val editor = backgroundScope.launch { phone.path(Tab.EXPLORE).last().whileShown() }
        phone.app.leftScreen()
        phone.comeBackAfter(0)
        val sent = host.paths.size
        advanceTimeBy(60_000)
        assertEquals(AppLock.State.LOCKED, phone.app.lock.state.value)
        assertTrue("the search has started", "login" in logs.state.value.text)
        assertTrue("the editor waits", editor.isActive)
        assertEquals(emptyList<String>(), host.paths.drop(sent))

        phone.app.lock.unlock()
        advanceTimeBy(5_000)
        val others = listOf("/api/mobile/v1/alerts/a-1/acknowledge", "/api/mobile/v1/bootstrap", "/api/srql/catalog")
        assertEquals(others, (host.paths.drop(sent) - "/api/query" - "/api/query").sorted())
    }

    /** The same alert is open in two tabs. */
    @Test
    fun anActionIsSentOnceAndSeenOnEveryScreenOfTheAlert() = runTest {
        val phone = signedInPhone()
        val screens = phone.screens
        val tabs = listOf(Tab.HOME, Tab.EXPLORE)
        for (tab in tabs) {
            screens.openAlert(tab, "a-1", "Disk full")
            look(phone.path(tab).last())
        }
        screens.alerts.change("a-1", "Disk full", AlertAction.Acknowledge)
        screens.alerts.change("a-1", "Disk full", AlertAction.Resolve)
        assertEquals(setOf("a-1"), screens.alerts.changing.value)
        phone.settle()
        assertEquals(listOf("a-1/acknowledge"), actions)
        assertEquals(emptySet<String>(), screens.alerts.changing.value)
        for (tab in tabs) {
            val screen = phone.path(tab).last() as AlertScreen
            assertEquals("Acknowledged.", screen.result.value?.message(host.host, formats))
            val alert = (screen.alert.state.value as PartState.Shown).value
            assertEquals("acknowledged", alert.status)
            assertTrue("what only the query knows stays", "metric_name" in alert.row)
        }
        assertNull(screens.alerts.result.value)
    }

    @Test
    fun anActionEndsInATextAlsoWhenTheUserHasLeft() = runTest {
        val phone = signedInPhone()
        val screens = phone.screens
        screens.openAlert(Tab.HOME, "a-1", "Disk full")
        screens.alerts.change("a-1", "Disk full", AlertAction.Resolve)
        screens.back(Tab.HOME)
        phone.settle()
        assertEquals("Resolved.", screens.alerts.result.value?.message(host.host, formats))
        screens.alerts.dismissResult()

        host.isReachable = false
        screens.alerts.change("a-1", "Disk full", AlertAction.Resolve)
        phone.settle()
        val message = screens.alerts.result.value?.message(host.host, formats).orEmpty()
        assertTrue(message, message.startsWith("Not resolved. host01.example.com cannot be reached."))
        host.isReachable = true
        advanceTimeBy(3_600_000)
        assertEquals("nothing is sent later", 1, actions.size)
    }
}
