package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.ArrowTestColumn
import com.serviceradar.mobile.core.ArrowTestFile
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DashboardsApiTest {
    private val sent = mutableListOf<HttpRequest>()

    private fun lastRequest() = with(sent.last()) {
        "$method ${url.removePrefix("https://host01.example.com/api/mobile/v1/dashboards")}" +
            body?.let { " ${it.decodeToString()}" }.orEmpty()
    }

    @Test
    fun callsTheContract() = runTest {
        var answer = ""
        val api =
            DashboardsApi(
                signedInSession { request ->
                    sent += request
                    if (answer.startsWith("{")) ok(answer) else ok(Documents.read(answer))
                },
            )

        answer = "dashboards_root"
        api.folder(null)
        assertEquals("GET ?page=0", lastRequest())
        api.folder("f-1", page = 2)
        assertEquals("GET ?folder=f-1&page=2", lastRequest())

        answer = "dashboards_search"
        api.search("B12 & more", page = 1)
        assertEquals("GET /search?q=B12+%26+more&page=1", lastRequest())

        answer = """{"favorite":false}"""
        assertFalse(api.setFavorite(DashboardType.PACKAGE, "site-map", true))
        assertEquals("""POST /favorite {"type":"package","id":"site-map","favorite":true}""", lastRequest())

        answer = "dashboard"
        api.dashboard("d-1", "f-1")
        assertEquals("GET /authored/d-1?folder=f-1", lastRequest())
        api.dashboard("d-1", null)
        assertEquals("GET /authored/d-1", lastRequest())

        answer = "panel_value"
        val authored = Dashboard.decode(Documents.read("dashboard"))
        val place = "/authored/${authored.id}/panels/p-1/data"
        api.panel(authored, "p-1", PanelInputs("f-1", mapOf("site" to "SITE01"), TimeRange.LAST_7_DAYS))
        val chosen = """{"folder":"f-1","variables":{"site":"SITE01"},"time":"last_7d"}"""
        assertEquals("POST $place $chosen", lastRequest())
        api.panel(authored, "p-1", PanelInputs(null, emptyMap(), null))
        val nothing = """{"folder":null,"variables":{},"time":null}"""
        assertEquals("POST $place $nothing", lastRequest())
    }

    @Test
    fun aPackageHasPlacesOfItsOwn() = runTest {
        val api = DashboardsApi(
            signedInSession { request ->
                sent += request
                ok(Documents.read(if ("/panels/" in request.url) "panel_map" else "dashboard_package"))
            },
        )
        val map = api.dashboard("example-package", null, DashboardType.PACKAGE)
        assertEquals("GET /package/example-package", lastRequest())
        val inputs = PanelInputs(null, emptyMap(), null)
        val body = """{"folder":null,"variables":{},"time":null}"""
        api.panel(map, "map-1", inputs)
        assertEquals("POST /package/example-package/panels/map-1/data $body", lastRequest())
        // The answer is not an Arrow file.
        assertTrue(
            runCatching {
                api.layer(map, "map-1", "sites", inputs)
            }.exceptionOrNull() is ApiException.Unexpected,
        )
        assertEquals("POST /package/example-package/panels/map-1/layers/sites/data $body", lastRequest())
        assertEquals(32 * 1024 * 1024, sent.last().maxResponseBytes)
        assertTrue(sent.last().headers.getValue("Accept").startsWith("application/vnd.apache.arrow.file"))
    }

    @Test
    fun aLayerHasRowsOrAReason() = runTest {
        var answer = ok(ByteArray(0))
        val api = DashboardsApi(signedInSession { answer })
        val map = Dashboard.decode(Documents.read("dashboard_package"), DashboardType.PACKAGE)

        suspend fun layer(next: HttpResponse): LayerResult {
            answer = next
            return api.layer(map, "map-1", "sites", PanelInputs(null, emptyMap(), null))
        }

        val file = ArrowTestFile(2, listOf(ArrowTestColumn.longs("ap_count", listOf(4, null)))).write()
        val headers = mapOf("X-ServiceRadar-Truncated" to "true", "x-serviceradar-unplaced" to "3")
        val rows = layer(HttpResponse(200, headers, file)) as LayerResult.Rows
        assertEquals(listOf(4L, null), List(rows.table.count) { rows.table.value("ap_count", it) })
        assertTrue(rows.isTruncated)
        assertEquals(3, rows.unplaced)
        assertFalse((layer(ok(file)) as LayerResult.Rows).isTruncated)

        for ((status, code) in listOf(403 to "forbidden", 409 to "starrocks_required", 502 to "query_failed")) {
            val body = """{"error":{"code":"$code","message":"Why"}}"""
            val failed = layer(HttpResponse(status, emptyMap(), body.toByteArray())) as LayerResult.Failed
            assertEquals(PanelError(PanelError.Code.valueOf(code.uppercase()), "Why"), failed.error)
        }
        suspend fun failure(status: Int, body: String) =
            runCatching { layer(HttpResponse(status, emptyMap(), body.toByteArray())) }.exceptionOrNull()
        // A proxy answers with the same status and no reason.
        assertTrue(failure(502, "<html>") is ApiException.ServerUnavailable)
        assertTrue(failure(404, """{"error":"not_found"}""") is ApiException.NotFound)
    }

    @Test
    fun anIdCannotLeadToAnotherPath() = runTest {
        val api = DashboardsApi(signedInSession { throw AssertionError("sent ${it.url}") })
        for (id in listOf("", "..", "a/b", "a?b", "a%2Fb", "é")) {
            assertTrue(id, runCatching { api.dashboard(id, null) }.exceptionOrNull() is ApiException.NotFound)
        }
    }
}
