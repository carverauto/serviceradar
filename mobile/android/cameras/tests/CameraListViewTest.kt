package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.SrqlResult
import com.serviceradar.mobile.explore.CameraTally
import com.serviceradar.mobile.explore.RowPage
import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Test

/** Which camera a tablet opens beside the list. */
class CameraListViewTest {
    private fun page(vararg cameras: Pair<String, String>): RowPage {
        val rows = cameras.joinToString { (id, status) -> """{"id":"$id","availability_status":"$status"}""" }
        return RowPage(SrqlResult.decode("""{"results":[$rows]}""".toByteArray()), Instant.EPOCH)
    }

    private val offline = page("gate-1" to "offline", "gate-2" to "offline").result.rows

    private fun first(online: PagedState<RowPage>, isCounted: Boolean = true): String? {
        val start = CameraStart(CameraTally.listed(offline, hasMore = false), offline.takeIf { isCounted })
        return CameraListView.of(start, online, isAsking = false) { "" }.first?.key
    }

    @Test
    fun theFirstCameraToOpenIsOnline() {
        assertEquals("hall", first(PagedState(listOf(page("hall" to "online", "yard" to "online")))))
        assertEquals("gate-1", first(PagedState(listOf(page()))))
    }

    @Test
    fun noCameraOpensBeforeTheListIsThere() {
        assertEquals(null, first(PagedState(listOf(page("hall" to "online"))), isCounted = false))
    }
}
