package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import org.junit.Assert.assertEquals
import org.junit.Test

class CameraTallyTest {
    private fun camera(state: String?, more: String = "") =
        row("""{"availability_status":${state?.let { "\"$it\"" }}$more}""")

    private fun sentence(vararg states: String?, hasMore: Boolean = false) =
        CameraTally.listed(states.map { camera(it) }, hasMore).sentence

    @Test
    fun theSentenceKnowsOneCameraAndAListThatGoesOn() {
        assertEquals("The camera is online", sentence("online"))
        assertEquals("The camera is not online", sentence("degraded"))
        assertEquals("All 2 cameras are online", sentence("online", "active"))
        assertEquals("The first 2 cameras are online", sentence("online", "active", hasMore = true))
        assertEquals("1 of the first 2 cameras is offline", sentence("online", "offline", hasMore = true))
        assertEquals(null, sentence())
    }

    @Test
    fun inEachStateTheOrderStays() {
        val states = listOf("online", "degraded", "offline", null, "available", "unavailable")
        val sorted = CameraState.faultsFirst(states.mapIndexed { index, state -> camera(state, ""","n":"$index"""") })
        assertEquals("253104", sorted.joinToString("") { it.text("n").orEmpty() })
    }

    @Test
    fun theWorstStateOfSeveralIsNotTheirFirst() {
        fun worst(vararg states: String?) = CameraState.worst(states.map { camera(it) })
        assertEquals(Severity.CRITICAL, worst("online", "degraded", "offline"))
        assertEquals(Severity.UNKNOWN, worst("online", null))
        assertEquals(Severity.OK, worst("online"))
        assertEquals(null, worst())
    }

    @Test
    fun aCameraThatWasJustActiveHasNoTime() {
        fun text(state: String, time: String) =
            CameraState.text(camera(state, ""","last_activity_at":"2026-06-12T${time}Z""""), NOW)
        assertEquals("Offline", text("offline", "11:58:01"))
        assertEquals("Offline, last active 2 min ago", text("offline", "11:58:00"))
        assertEquals("Online", text("online", "09:00:00"))
    }
}
