package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.boolean
import com.serviceradar.mobile.core.int
import com.serviceradar.mobile.core.map.MapLayer
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.MapRows
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.MapLink
import com.serviceradar.mobile.dashboards.view.MapView
import com.serviceradar.mobile.dashboards.view.PanelView
import java.io.File
import java.io.IOException
import java.time.Instant
import java.time.ZoneOffset
import java.util.Locale
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.double
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the user reads about a map. The cases of mobile/map/tests/panel.json are those of iOS too. */
class MapViewTest {
    private val cases = Json.parseToJsonElement(File("map/tests/panel.json").readText()).jsonObject
    private val formats = Formats(ZoneOffset.ofHours(2), Locale.GERMANY)
    private val loadedAt = Instant.parse("2026-05-04T10:20:30Z")

    private fun view(state: PanelState) = PanelView.of(state, formats) { "Not reachable." }

    @Test
    fun aMapSaysWhatIsMissing() {
        for (case in cases.getValue("panels").jsonArray.map { it.jsonObject }) {
            val name = case.string("name")
            val view = view(state(case.getValue("data"), case.getValue("answers").jsonObject))
            val map = (view.body as PanelView.Body.Map).map
            assertEquals(name, case.string("description"), map.description)
            case["listed"]?.let { titles ->
                assertEquals(name, titles.jsonArray.map { it.jsonPrimitive.content }, map.listed.map { it.title })
            }
            assertEquals(name, case.getValue("notes").jsonArray.map { it.jsonPrimitive.content }, view.notes)
            assertEquals(name, case.boolean("can_retry"), view.canRetry)
        }
    }

    @Test
    fun aMapWithOnlyNewerLayersOpensInTheBrowser() {
        val case = cases.getValue("only_newer_layers").jsonObject
        val view = view(state(case.getValue("data"), JsonObject(emptyMap())))
        val message = checkNotNull(case.string("message"))
        assertEquals(PanelView(PanelView.Body.Message(message, opensInBrowser = true)), view)
    }

    @Test
    fun aRowHasATitleDetailsAndALink() {
        for (case in cases.getValue("rows").jsonArray.map { it.jsonObject }) {
            val name = case.string("name")
            val layer = layer(case.getValue("layer").jsonObject, case.getValue("row").jsonObject)
            val row = layer.row(0)
            assertEquals(name, case.string("title"), row.title)
            assertEquals(name, case.string("detail"), row.detail)
            val fields = case.getValue("fields").jsonArray.map { field ->
                field.jsonArray.map { it.jsonPrimitive.content }
            }
            assertEquals(name, fields, row.fields.map { listOf(it.label, it.value) })
            assertEquals(name, case["link"] as? JsonObject, layer.link(0)?.let(::json))
        }
    }

    @Test
    fun aTimeIsThatOfThePhone() {
        val definition =
            """{"id":"sites","type":"scatterplot","position":["x","y"],"sheet":{"fields":["last_seen"]}}"""
        val row = """{"last_seen":"2026-05-04T22:30:00Z"}"""
        val layer = layer(Json.parseToJsonElement(definition).jsonObject, Json.parseToJsonElement(row).jsonObject)
        assertEquals("Last seen: 05.05.2026, 00:30", layer.row(0).detail)
    }

    @Test
    fun rowsThatCouldNotBeRenewedStayWithTheirTime() {
        val case = cases.getValue("panels").jsonArray.first().jsonObject
        val state = state(case.getValue("data"), case.getValue("answers").jsonObject)
        val offline = ApiException.Offline(IOException())
        val view = view(state.copy(layers = state.layers.mapValues { it.value.copy(failure = offline) }))
        assertEquals(listOf("Data from 12:20. Not reachable."), view.notes)
        assertTrue(view.canRetry)
        assertEquals(listOf(1), (view.body as PanelView.Body.Map).map.layers.map { it.count })
    }

    @Test
    fun aTapOnRowsThatWereJustRenewedOpensTheTappedOnes() {
        val definition =
            Json.parseToJsonElement("""{"id":"sites","type":"scatterplot","position":["x","y"]}""").jsonObject
        val before = layer(definition, JsonObject(emptyMap()))
        val map = MapView(camera = null, layers = listOf(layer(definition, JsonObject(emptyMap()))))
        assertSame(before.drawn, map.layer(before.drawn)?.drawn)
        assertNull(map.copy(layers = emptyList()).layer(before.drawn))
    }

    private fun json(link: MapLink) = JsonObject(
        when (link) {
            is MapLink.Device -> mapOf("label" to link.label, "type" to "device", "id" to link.uid)

            is MapLink.Alert -> mapOf("label" to link.label, "type" to "alert", "id" to link.id)

            is MapLink.OfDashboard ->
                mapOf("label" to link.label, "type" to link.type.name.lowercase(), "id" to link.id)
        }.mapValues { JsonPrimitive(it.value) },
    )

    private fun layer(definition: JsonObject, row: JsonObject) =
        MapView.Layer(MapLayerRows(checkNotNull(MapLayer.parse(definition)), RepeatedRow(row, 1)), formats)

    private fun state(data: JsonElement, answers: JsonObject): PanelState {
        val document =
            """{"panel_id":"map-1","type":"map","generated_at":"$loadedAt","error":null,"data":$data}"""
        val result = PanelResult.decode(document.toByteArray())
        val layers = (result.data as MapData).drawable.associate { layer ->
            layer.id to (answers[layer.id]?.jsonObject?.let { answered(layer, it) } ?: LayerState(layer))
        }
        return PanelState(result, layers = layers)
    }

    private fun answered(layer: MapLayer, answer: JsonObject): LayerState {
        val error = answer["error"]?.jsonObject
        val count = answer.int("count")
        return when {
            error != null -> LayerState(layer).copy(
                loadedAt = loadedAt,
                error = PanelError(
                    PanelError.Code.valueOf(checkNotNull(error.string("code")).uppercase()),
                    checkNotNull(error.string("message")),
                ),
            )

            count != null -> LayerState(
                MapLayerRows(layer, RepeatedRow(JsonObject(emptyMap()), count)),
                loadedAt,
                isTruncated = answer.boolean("truncated") == true,
                unplaced = answer.int("unplaced") ?: 0,
            )

            else -> LayerState(layer).copy(failure = ApiException.Offline(IOException()))
        }
    }
}

private class RepeatedRow(private val fields: JsonObject, override val count: Int) : MapRows {
    override fun value(field: String, row: Int): Any? {
        val value = fields[field]?.jsonPrimitive ?: return null
        return when {
            value is JsonNull -> null
            value.isString -> value.content
            else -> value.booleanOrNull ?: value.longOrNull ?: value.double
        }
    }
}
