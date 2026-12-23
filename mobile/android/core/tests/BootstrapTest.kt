package com.serviceradar.mobile.core

import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class BootstrapTest {
    private fun decode(json: String) = Bootstrap.decode(json.toByteArray())

    @Test
    fun keepsWhatThisAppDoesNotKnow() {
        val bootstrap =
            decode(
                """
                {"api_level":1,"added_later":{},"user":{"id":"user-1"},
                 "permissions":["devices.view","teleport.use",7],
                 "features":[{"id":"flows","available":false,"reason":"starrocks_required"},
                             {"id":"teleport","available":true,"reason":null,"range":3},
                             {"available":true},"text",
                             {"id":"no_state"},{"id":"text_state","available":"yes"}],
                 "home_dashboard":null}
                """,
            )
        assertEquals("user-1", (bootstrap.user["id"] as JsonPrimitive).content)
        assertEquals(setOf("devices.view", "teleport.use"), bootstrap.permissions)
        assertEquals(
            listOf(Feature("flows", false, "starrocks_required"), Feature("teleport", true, null)),
            bootstrap.features,
        )
        assertNull(bootstrap.homeDashboard)
    }

    @Test
    fun refusesOtherDocumentsAndLevels() {
        for (json in listOf("", "[]", """{"api_level":1}""")) {
            assertThrows(json, ApiException.Unexpected::class.java) { decode(json) }
        }
        val failure = assertThrows(IncompatibleInstallationException::class.java) { decode("""{"api_level":2}""") }
        assertEquals(IncompatibleInstallationException.Problem.APP_TOO_OLD, failure.problem)
    }
}
