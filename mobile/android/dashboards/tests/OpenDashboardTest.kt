package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.string
import java.io.IOException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OpenDashboardTest {
    /** The text of every answer names the panel and the inputs it was made for. */
    private class PanelServer : HttpTransport {
        val asked = mutableListOf<String>()
        val delays = mutableMapOf<String, Long>()
        var failing = emptySet<String>()

        override suspend fun send(request: HttpRequest): HttpResponse {
            val panel = request.url.substringAfter("/panels/").substringBefore("/")
            val site = checkNotNull(request.json.getValue("variables").jsonObject.string("site"))
            val text = listOfNotNull(panel, site, request.json.string("time")).joinToString(" ")
            asked += text
            // An answer also arrives when the app has given up on it.
            withContext(NonCancellable) { delay(delays[site] ?: 10) }
            if (panel in failing) throw IOException("request lost")
            return ok(
                """{"panel_id":"$panel","type":"stat","generated_at":"2026-05-04T10:00:00Z","error":null,
                    "data":{"kind":"value","value":1,"text":"$text"}}""",
            )
        }
    }

    private val server = PanelServer()

    private fun TestScope.open() = OpenDashboard(
        Dashboard.decode(Documents.read("dashboard")),
        DashboardsApi(signedInSession(server), Dispatchers.Unconfined),
        backgroundScope,
    )

    private fun OpenDashboard.panel(id: String) = state.value.panels.getValue(id)

    private fun OpenDashboard.text(id: String) = (panel(id).result?.data as? PanelData.Value)?.text

    @Test
    fun loadsEveryPanelWithTheDefaults() = runTest {
        val open = open()
        assertEquals("22222222-2222-4222-8222-222222222222", open.state.value.inputs.folderId)
        assertEquals(mapOf("site" to "SITE01", "limit" to "10"), open.state.value.inputs.variables)
        open.reload()
        assertTrue(open.panel("panel-up").loading)
        delay(20)
        val panels = listOf("panel-traffic", "panel-down", "panel-up", "panel-cameras")
        assertEquals(panels.map { "$it SITE01" }, server.asked)
        assertEquals("panel-up SITE01", open.text("panel-up"))
        assertFalse(open.panel("panel-up").loading)
    }

    @Test
    fun aLateAnswerForOlderInputsIsDropped() = runTest {
        server.delays["SITE01"] = 1_000
        val open = open()
        open.reload()
        delay(5)
        open.setVariable("site", "SITE02")
        delay(20)
        assertEquals("panel-up SITE02", open.text("panel-up"))
        delay(2_000)
        assertEquals("panel-up SITE02", open.text("panel-up"))
        assertEquals(8, server.asked.size)
    }

    @Test
    fun changedInputsHideTheOldDataAndLoadEveryPanel() = runTest {
        val open = open()
        open.reload()
        delay(20)
        open.setTimeRange(TimeRange.LAST_24_HOURS)
        assertNull(open.text("panel-up"))
        assertTrue(open.panel("panel-up").loading)
        delay(20)
        assertEquals("panel-up SITE01 last_24h", open.text("panel-up"))
        assertEquals("panel-traffic SITE01 last_24h", open.text("panel-traffic"))

        open.setTimeRange(TimeRange.LAST_24_HOURS)
        open.setVariable("unknown", "1")
        delay(20)
        assertEquals(8, server.asked.size)
    }

    @Test
    fun aPanelThatFailsKeepsItsDataAndLeavesTheOthersAlone() = runTest {
        val open = open()
        open.reload()
        delay(20)
        server.failing = setOf("panel-up")
        open.reload()
        assertEquals("panel-up SITE01", open.text("panel-up"))
        delay(20)
        assertTrue(open.panel("panel-up").failure is ApiException.Offline)
        assertEquals("panel-up SITE01", open.text("panel-up"))
        assertNull(open.panel("panel-down").failure)

        server.failing = emptySet()
        open.reload("panel-up")
        delay(20)
        assertNull(open.panel("panel-up").failure)
        assertEquals(9, server.asked.size)
    }

    @Test
    fun aClosedDashboardAsksForNothingMore() = runTest {
        val open = open()
        open.close()
        open.reload()
        open.setVariable("site", "SITE02")
        open.setTimeRange(TimeRange.LAST_24_HOURS)
        delay(20)
        assertEquals(emptyList<String>(), server.asked)
    }
}
