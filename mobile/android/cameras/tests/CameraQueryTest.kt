package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.dashboards.SrqlResult
import org.junit.Assert.assertEquals
import org.junit.Test

class CameraQueryTest {
    private fun camera(row: String): Camera? =
        Camera.of(SrqlResult.decode("""{"results":[$row]}""".toByteArray()).rows.single())

    @Test
    fun textOfAUserOrACameraStaysInItsQuotes() {
        val vendor = "Example \"A\" Corp"
        val query = CameraQuery().choosing(CameraQuery.vendors(listOf(vendor)), vendor).searching(" gate \n B\" or ")
        val expected =
            """in:camera_sources vendor:"Example \"A\" Corp" display_name:"%gate   B\" or%" sort:display_name:asc"""
        assertEquals(expected, query.text)
        assertEquals(CameraQuery().text, query.choosing(CameraQuery.vendors(emptyList()), null).searching(" ").text)
    }

    @Test
    fun aCameraIsReadFromBothFormsOfAnAnswer() {
        val fields = """{"id":"camera-1","vendor":"Example Corp","availability_status":"degraded"}"""
        val camera = checkNotNull(camera(fields))
        assertEquals(listOf("Example Corp", "Degraded"), listOf(camera.name, camera.row.value))
        assertEquals(camera, camera("""{"payload":$fields}"""))
    }

    @Test
    fun aRowThatNamesNoCameraIsLeftOut() {
        for (id in listOf("null", "\"\"", "\"../users\"")) assertEquals(id, null, camera("""{"id":$id}"""))
    }
}
