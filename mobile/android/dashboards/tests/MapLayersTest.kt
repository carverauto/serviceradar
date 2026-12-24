package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.ArrowTestColumn
import com.serviceradar.mobile.core.ArrowTestFile
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.VirtualClock
import com.serviceradar.mobile.core.string
import java.io.IOException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/** The layers of a map panel, each loaded by itself: "links" after 10 ms and "sites" after 100. */
class MapLayersTest {
    private class MapServer : HttpTransport {
        val answers = mutableMapOf<String, () -> HttpResponse>()
        val asked = mutableListOf<String>()

        override suspend fun send(request: HttpRequest): HttpResponse {
            val name = request.url.substringAfter("/panels/").removeSuffix("/data").substringAfterLast("/")
            val region = request.json.getValue("variables").jsonObject.string("region")
            asked += "$name $region"
            // An answer also arrives when the app has given up on it.
            withContext(NonCancellable) { delay(if (name == "sites") 100 else 10) }
            answers[name]?.let { return it() }
            return when (name) {
                "map-1" -> ok(Documents.read("panel_map"))
                "stat-1" -> ok(Documents.read("panel_value"))
                else -> ok(rows(if (region == "north") 3 else 5))
            }
        }
    }

    private val server = MapServer()
    private var panelsGone = 0

    private fun TestScope.open() = OpenDashboard(
        Dashboard.decode(Documents.read("dashboard_package"), DashboardType.PACKAGE),
        DashboardsApi(signedInSession(server), Dispatchers.Unconfined),
        backgroundScope,
        VirtualClock(testScheduler),
    ) { panelsGone++ }

    private val OpenDashboard.map: PanelState
        get() = state.value.panels.getValue("map-1")

    private fun OpenDashboard.layer(id: String) = map.layers.getValue(id)

    private fun OpenDashboard.count(id: String) = layer(id).drawn.rows.count

    @Test
    fun eachLayerHasItsOwnAnswer() = runTest {
        val refusal = """{"error":{"code":"starrocks_required","message":"This needs StarRocks."}}"""
        server.answers["links"] = { HttpResponse(409, emptyMap(), refusal.toByteArray()) }
        val open = open()
        open.reload("map-1")
        delay(50)
        assertEquals(PanelError.Code.STARROCKS_REQUIRED, open.layer("links").error?.code)
        assertNull(open.layer("sites").loadedAt)
        assertTrue("a layer is on its way", open.map.loading)
        delay(100)
        assertEquals(3, open.count("sites"))
        assertFalse(open.map.loading)

        // The rows stay the same until there are new ones, so that the map is not drawn again.
        val drawn = open.layer("sites").drawn
        server.answers["links"] = { ok(rows(1)) }
        server.answers["sites"] = { throw IOException("request lost") }
        open.reload("map-1")
        delay(50)
        assertSame(drawn, open.layer("sites").drawn)
        delay(100)
        assertSame(drawn, open.layer("sites").drawn)
        assertTrue(open.layer("sites").failure is ApiException.Offline)
        assertEquals(1, open.count("links"))
        assertNull(open.layer("links").error)
        assertEquals(0, panelsGone)
    }

    @Test
    fun aLateLayerForOlderInputsIsDropped() = runTest {
        val open = open()
        open.reload("map-1")
        delay(50)
        assertEquals(3, open.count("links"))
        open.setVariable("region", "south")
        assertTrue(open.map.layers.isEmpty())
        // The older answer for "sites" arrives here.
        delay(65)
        assertNull(open.layer("sites").loadedAt)
        delay(100)
        assertEquals(listOf(5, 5), listOf("links", "sites").map { open.count(it) })
        assertEquals(1, server.asked.count { it == "sites south" })
    }

    @Test
    fun aChangedLayerShowsItsNewDefinitionAlsoWhenItsRowsFail() = runTest {
        val open = open()
        open.reload("map-1")
        delay(200)
        val before = open.layer("sites").drawn.layer
        val changed = Documents.read("panel_map").decodeToString()
            .replace("\"default_fill_color\": \"muted\"", "\"default_fill_color\": \"critical\"")
        server.answers["map-1"] = { ok(changed) }
        server.answers["sites"] = { throw IOException("request lost") }
        open.reload("map-1")
        delay(200)
        val described = (open.map.result?.data as MapData).drawable.single { it.id == "sites" }
        assertNotEquals(before, described)
        assertEquals(described, open.layer("sites").drawn.layer)
        assertTrue(open.layer("sites").failure is ApiException.Offline)
    }

    @Test
    fun aMapThatLeftTheScreenKeepsNoRowsAndLoadsThemAgain() = runTest {
        val open = open()
        open.reload()
        delay(50)
        open.dropMaps()
        delay(100)
        assertEquals(PanelState(), open.map)
        // Other panels stay as they are.
        assertTrue(open.state.value.panels.getValue("stat-1").result != null)

        server.asked.clear()
        val look = launch { open.keepFresh() }
        delay(200)
        assertEquals(listOf("map-1 north", "links north", "sites north"), server.asked)
        assertEquals(3, open.count("sites"))
        look.cancel()
    }

    @Test
    fun aLayerThatIsGoneMeansAnotherDashboard() = runTest {
        server.answers["links"] = { HttpResponse(404, emptyMap(), ByteArray(0)) }
        open().reload("map-1")
        delay(200)
        assertEquals(1, panelsGone)
    }

    @Test
    fun aGoneLayerIsNotReportedAgainWhenThePanelCannotBeAsked() = runTest {
        server.answers["links"] = { HttpResponse(404, emptyMap(), ByteArray(0)) }
        val open = open()
        open.reload("map-1")
        delay(200)
        assertEquals(1, panelsGone)

        server.answers["map-1"] = { throw IOException("request lost") }
        open.reload("map-1")
        delay(200)
        assertTrue(open.map.failure is ApiException.Offline)
        assertNull(open.layer("links").failure)
        assertEquals(1, panelsGone)
    }

    @Test
    fun aBusyServerIsLeftAloneAlsoWhenOnlyALayerSaysSo() = runTest {
        server.answers["links"] = { HttpResponse(503, mapOf("Retry-After" to "300"), ByteArray(0)) }
        val open = open()
        val look = launch { open.keepFresh() }
        delay(290_000)
        assertEquals(1, server.asked.count { it == "map-1 north" })
        delay(20_000)
        assertEquals(2, server.asked.count { it == "map-1 north" })
        look.cancel()
    }
}

private fun rows(count: Int) =
    ArrowTestFile(count, listOf(ArrowTestColumn.longs("ap_count", List(count) { 1L }))).write()
