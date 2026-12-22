package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.HttpRequest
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
        api.panel("d-1", "p-1", PanelInputs("f-1", mapOf("site" to "SITE01"), TimeRange.LAST_7_DAYS))
        val chosen = """{"folder":"f-1","variables":{"site":"SITE01"},"time":"last_7d"}"""
        assertEquals("POST /authored/d-1/panels/p-1/data $chosen", lastRequest())
        api.panel("d-1", "p-1", PanelInputs(null, emptyMap(), null))
        val nothing = """{"folder":null,"variables":{},"time":null}"""
        assertEquals("POST /authored/d-1/panels/p-1/data $nothing", lastRequest())
    }

    @Test
    fun anIdCannotLeadToAnotherPath() = runTest {
        val api = DashboardsApi(signedInSession { throw AssertionError("sent ${it.url}") })
        for (id in listOf("", "..", "a/b", "a?b", "a%2Fb", "é")) {
            assertTrue(id, runCatching { api.dashboard(id, null) }.exceptionOrNull() is ApiException.NotFound)
        }
    }
}
