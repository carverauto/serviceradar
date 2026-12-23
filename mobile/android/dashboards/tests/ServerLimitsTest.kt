package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.ArrowTestColumn
import com.serviceradar.mobile.core.ArrowTestFile
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.map.MapCamera
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.PanelView
import java.time.ZoneOffset
import java.util.Locale
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Answers that break the rules of the server. The app shows what it safely can, and never fails because of them. */
class ServerLimitsTest {
    private fun dashboard(change: (MutableMap<String, JsonElement>) -> Unit): Dashboard {
        val document = Json.parseToJsonElement(Documents.read("dashboard_package").decodeToString()).jsonObject
        return Dashboard.decode(JsonObject(document.toMutableMap().also(change)).toString().toByteArray())
    }

    private fun basemap(light: String?, dark: String?, attribution: String?) = dashboard { document ->
        val fields = mapOf("light_url" to light, "dark_url" to dark, "attribution" to attribution)
        val present = fields.mapNotNull { (key, value) -> value?.let { key to JsonPrimitive(it) } }
        document["basemap"] = JsonObject(present.toMap())
    }.basemap

    private fun map(data: String) =
        PanelResult.decode(
            """{"panel_id":"map-1","type":"map","generated_at":"2027-01-02T10:20:30Z","error":null,"data":$data}"""
                .toByteArray(),
        ).data as MapData

    @Test
    fun aBasemapIsAnHttpsAddressWithAnAttribution() {
        val good = "https://tiles.example.com/{z}/{x}/{y}.png"
        assertNotNull(basemap(good, good, "Example Maps"))
        val unsafe = listOf(
            "http://tiles.example.com/{z}/{x}/{y}.png",
            "file:///data/{z}/{x}/{y}.png",
            "asset://tiles/{z}/{x}/{y}.png",
            "mbtiles:///tiles.mbtiles",
            "https://user:secret@tiles.example.com/{z}/{x}/{y}.png",
            "https:///{z}/{x}/{y}.png",
            "",
        )
        for (address in unsafe) {
            assertNull(address, basemap(address, good, "Example Maps"))
            assertNull(address, basemap(good, address, "Example Maps"))
        }
        assertNull(basemap(good, good, " "))
        // The dashboard still opens, with the app's own outline.
        assertNull(basemap(good, null, "Example Maps"))
    }

    @Test
    fun panelsAndLayersCountOnceAndRefreshAtMostDaily() {
        val twice = dashboard { document ->
            val panels = document.getValue("panels").toString().removePrefix("[").removeSuffix("]")
            val slow = panels.replaceFirst(Regex("\"refresh_seconds\":\\s*\\d+"), "\"refresh_seconds\":2147483647")
            document["panels"] = Json.parseToJsonElement("[$slow,$panels]")
        }
        assertEquals(twice.panels.map { it.id }.distinct(), twice.panels.map { it.id })
        assertEquals(86_400, twice.panels.first().refreshSeconds)
    }

    @Test
    fun aVariableCountsOnce() {
        val region = """{"name":"region","label":"Region","type":"string",""" +
            """"options":["north","south"],"default":"north"}"""
        val again = region.replace("\"Region\"", "\"Region again\"")
        val once = dashboard { it["variables"] = Json.parseToJsonElement("[$region]") }
        val twice = dashboard { it["variables"] = Json.parseToJsonElement("[$region,$again]") }
        assertEquals(listOf("Region"), twice.variables.map { it.label })
        assertTrue(twice.hasSameContentAs(once))
    }

    @Test
    fun aMapStartsOnlyAtAPlaceOnTheMap() {
        fun camera(view: String) = map("""{"kind":"map","fit":false,"view":$view,"layers":[]}""").camera
        assertEquals(MapCamera(10.5, 50.0, 4.0), camera("""{"longitude":10.5,"latitude":50,"zoom":4}"""))
        for (view in listOf(
            """{"longitude":10.5,"latitude":95,"zoom":4}""",
            """{"longitude":190,"latitude":50,"zoom":4}""",
            """{"longitude":10.5,"latitude":50,"zoom":-1}""",
            """{"longitude":10.5,"latitude":50,"zoom":40}""",
        )) {
            assertNull(view, camera(view))
        }
    }

    @Test
    fun anAvailabilityCanBeAPartOfAWhole() {
        val result = PanelResult.decode(
            """{"panel_id":"a","type":"availability","generated_at":"2027-01-02T10:20:30Z","error":null,
            "data":{"kind":"availability","ratio":0.994,"available":99.4,"total":100,"text":"99.4%",
            "label":null,"severity":null}}""".toByteArray(),
        )
        val data = result.data as PanelData.Availability
        assertEquals(99.4, checkNotNull(data.available), 0.0)
        val view = PanelView.of(PanelState(result), Formats(ZoneOffset.UTC, Locale.ROOT)) { "" }
        assertEquals("99.4 of 100", (view.body as PanelView.Body.Figure).detail)
    }

    @Test
    fun aMapIsNotEmptyBeforeItsLayersAreAsked() {
        val data = """{"kind":"map","fit":true,"view":null,
            "layers":[{"id":"sites","type":"scatterplot","position":["longitude","latitude"]}]}"""
        val result = PanelResult.decode(
            """{"panel_id":"map-1","type":"map","generated_at":"2027-01-02T10:20:30Z","error":null,"data":$data}"""
                .toByteArray(),
        )
        val view = PanelView.of(PanelState(result), Formats(ZoneOffset.UTC, Locale.ROOT)) { "" }
        assertEquals(emptyList<String>(), view.notes)
    }

    @Test
    fun aPageAfterThisOneComesAfterIt() {
        for (next in listOf(0, -1)) {
            val folder = """{"folder":null,"breadcrumbs":[],"folders":[],"dashboards":[],"templates":[],
                "favorites":[],"next_page":$next}"""
            assertNull(FolderPage.decode(folder.toByteArray()).next)
            assertNull(SearchPage.decode("""{"folders":[],"dashboards":[],"next_page":$next}""".toByteArray()).next)
        }
        assertEquals(2, SearchPage.decode("""{"folders":[],"dashboards":[],"next_page":2}""".toByteArray()).next)
    }

    @Test
    fun aLayerAnswerThatTheClientHandlesIsNoReason() = runTest {
        var answer = ok(ByteArray(0))
        val api = DashboardsApi(signedInSession { answer })
        val map = Dashboard.decode(Documents.read("dashboard_package"), DashboardType.PACKAGE)
        val reason = """{"error":{"code":"query_failed","message":"Why"}}""".toByteArray()

        suspend fun failure(status: Int): Throwable? {
            answer = HttpResponse(status, emptyMap(), reason)
            return runCatching { api.layer(map, "map-1", "sites", PanelInputs(null, emptyMap(), null)) }
                .exceptionOrNull()
        }
        assertTrue(failure(404) is ApiException.NotFound)
        assertTrue(failure(429) is ApiException.ServerUnavailable)
        assertTrue(failure(503) is ApiException.ServerUnavailable)

        val file = ArrowTestFile(1, listOf(ArrowTestColumn.longs("ap_count", listOf(4)))).write()
        answer = HttpResponse(200, mapOf("x-serviceradar-unplaced" to "-2"), file)
        val rows = api.layer(map, "map-1", "sites", PanelInputs(null, emptyMap(), null)) as LayerResult.Rows
        assertEquals(0, rows.unplaced)
    }
}
