package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.dashboards.SrqlResult
import java.io.File
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Test

class CameraQueryTest {
    private fun camera(row: String): Camera? =
        Camera.of(SrqlResult.decode("""{"results":[$row]}""".toByteArray()).rows.single())

    @Test
    fun writesTheQueriesOfTheContract() {
        val examples = Json.parseToJsonElement(File(checkNotNull(System.getenv("QUERIES"))).readText()).jsonArray
            .map { it.jsonObject }
            .filter { it.text("list") == "cameras" }
        val unused = CameraQuery.AVAILABILITY.choices.map { it.title }.toMutableSet()
        for (example in examples) {
            var query = CameraQuery().searching(example.text("search").orEmpty())
            for ((group, choice) in example.getValue("choices").jsonObject) {
                val title = choice.jsonPrimitive.content
                val groups = listOf(CameraQuery.AVAILABILITY, CameraQuery.vendors(listOf(title)))
                query = query.choosing(groups.single { it.title == group }, title)
                unused -= title
            }
            assertEquals(example.text("id"), example.text("text"), query.text)
        }
        assertEquals("no example has these choices", emptySet<String>(), unused)
    }

    /** The server parses and runs each of these texts in its own tests. */
    @Test
    fun theOverviewAsksTheQueriesOfTheContract() {
        val file = File(checkNotNull(System.getenv("QUERIES"))).resolveSibling("page_queries.json")
        val contract = Json.parseToJsonElement(file.readText()).jsonArray.map { it.jsonObject }
            .associate { it.text("id") to it.text("text") }.filterKeys { it.orEmpty().startsWith("cameras_") }
        val queries = mapOf(
            "cameras_by_state" to CameraQuery.BY_STATE.text,
            "cameras_not_online_first" to CameraQuery.NOT_ONLINE_FIRST.text,
            "cameras_online" to CameraQuery.ONLINE.text,
        )
        assertEquals(contract, queries)
    }

    private fun JsonObject.text(name: String) = getValue(name).jsonPrimitive.contentOrNull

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
