package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.map.MapBounds
import com.serviceradar.mobile.core.map.MapFeatures
import com.serviceradar.mobile.core.map.MapLayer
import com.serviceradar.mobile.core.map.MapPalette
import com.serviceradar.mobile.core.map.MapPosition
import com.serviceradar.mobile.core.map.MapRows
import com.serviceradar.mobile.core.map.linePoints
import com.serviceradar.mobile.core.map.mapStyle
import java.io.File
import kotlin.math.abs
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.double
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The cases of mobile/map/tests, which the Swift core has to pass too. */
class MapCasesTest {
    @Test
    fun rowsBecomeFeatures() = forEach("features") { case ->
        val rows = case.getValue("rows").jsonArray.map { it.jsonObject }
        val features = MapFeatures.of(layer(case.getValue("layer")), JsonRows(rows), palette(case.getValue("theme")))
        val drawn = Json.parseToJsonElement(features.geoJson).jsonObject.getValue("features").jsonArray.map {
            buildJsonObject {
                put("properties", it.jsonObject.getValue("properties"))
                put("coordinates", it.jsonObject.getValue("geometry").jsonObject.getValue("coordinates"))
            }
        }
        assertSame(case.getValue("features"), JsonArray(drawn), "features")
        assertSame(case.getValue("bounds"), json(features.bounds), "bounds")
    }

    @Test
    fun layersThatCannotBeDrawnAreRefused() = forEach("undrawable") { assertNull(MapLayer.parse(it)) }

    @Test
    fun numbersOutsideTheContractAreLimited() = forEach("limited") { case ->
        fun style(key: String) = Json.parseToJsonElement(
            mapStyle(listOf(layer(case.getValue(key))), MapPalette.Light, null, "asset://map"),
        )
        assertSame(style("drawn_as"), style("layer"), "style")
        val rows = case["rows"]?.jsonArray?.map { it.jsonObject } ?: return@forEach
        fun features(key: String) = Json.parseToJsonElement(
            MapFeatures.of(layer(case.getValue(key)), JsonRows(rows), MapPalette.Light).geoJson,
        )
        assertSame(features("drawn_as"), features("layer"), "features")
    }

    @Test
    fun arcsFollowTheSharedCurve() = forEach("arcs") { case ->
        val arc = linePoints(position(case.getValue("from")), position(case.getValue("to")), curved = true)
        assertEquals(25, arc.size)
        for ((index, expected) in case.getValue("points").jsonObject) {
            val point = arc[index.toInt()]
            assertSame(expected, numbers(point.longitude, point.latitude), "point $index")
        }
    }

    @Test
    fun theMapFitsItsData() = forEach("fit") { case ->
        val all = case.getValue("bounds").jsonArray.map { bounds ->
            val (west, south, east, north) = bounds.jsonArray.map { it.jsonPrimitive.double }
            MapBounds(west, south, east, north)
        }
        assertSame(case.getValue("expected"), json(MapBounds.around(all)), "fit")
    }

    @Test
    fun textOnAClusterStandsOut() {
        for (case in cases.getValue("contrast").jsonArray) {
            val (theme, fill, expected) = case.jsonArray
            assertEquals(expected.jsonPrimitive.content, palette(theme).textOn(fill.jsonPrimitive.content))
        }
    }

    @Test
    fun theStyleIsTheSharedOne() {
        val case = read("style.json")
        val style = mapStyle(
            case.getValue("layers").jsonArray.map(::layer),
            palette(case.getValue("theme")),
            null,
            case.getValue("assets").jsonPrimitive.content,
        )
        assertSame(case.getValue("style"), Json.parseToJsonElement(style), "style")
    }

    @Test
    fun tilesCoverTheOutlineAndLieBelowTheData() {
        val case = read("tiles.json")
        val address = case.getValue("tiles").jsonPrimitive.content
        val text = mapStyle(case.getValue("layers").jsonArray.map(::layer), MapPalette.Light, address, "asset://map")
        val style = Json.parseToJsonElement(text).jsonObject
        assertSame(case.getValue("source"), style.getValue("sources").jsonObject.getValue("map:tiles"), "source")
        val layers = style.getValue("layers").jsonArray.map { it.jsonObject }
        assertEquals(case.getValue("order").jsonArray.toList(), layers.map { it.getValue("id") })
        val tiles = layers.single { it.getValue("id") == JsonPrimitive("map:tiles") }
        assertSame(case.getValue("style_layer"), tiles, "style layer")
    }

    private val cases = read("cases.json")

    private fun forEach(section: String, check: (JsonObject) -> Unit) {
        for (case in cases.getValue(section).jsonArray) {
            try {
                check(case.jsonObject)
            } catch (failure: AssertionError) {
                throw AssertionError("${case.jsonObject["name"] ?: case}: ${failure.message}", failure)
            }
        }
    }
}

private class JsonRows(private val rows: List<JsonObject>) : MapRows {
    override val count = rows.size

    override fun value(field: String, row: Int): Any? {
        val value = rows[row][field]?.jsonPrimitive ?: return null
        return when {
            value is JsonNull -> null
            value.isString -> value.content
            else -> value.booleanOrNull ?: value.longOrNull ?: value.double
        }
    }
}

private fun read(name: String) = Json.parseToJsonElement(File("map/tests/$name").readText()).jsonObject

private fun layer(json: JsonElement) = checkNotNull(MapLayer.parse(json.jsonObject))

private fun palette(theme: JsonElement) = when (theme.jsonPrimitive.content) {
    "light" -> MapPalette.Light
    "dark" -> MapPalette.Dark
    else -> error("unknown theme")
}

private fun position(json: JsonElement): MapPosition {
    val (longitude, latitude) = json.jsonArray.map { it.jsonPrimitive.double }
    return MapPosition(longitude, latitude)
}

private fun json(bounds: MapBounds?) = bounds?.let { numbers(it.west, it.south, it.east, it.north) } ?: JsonNull

private fun numbers(vararg values: Double) = JsonArray(values.map(::JsonPrimitive))

/** Numbers may differ by rounding, everything else must be equal. */
private fun assertSame(expected: JsonElement, actual: JsonElement, path: String) {
    when {
        expected is JsonObject && actual is JsonObject -> {
            assertEquals("keys of $path", expected.keys, actual.keys)
            expected.forEach { (key, value) -> assertSame(value, actual.getValue(key), "$path.$key") }
        }

        expected is JsonArray && actual is JsonArray -> {
            assertEquals("length of $path", expected.size, actual.size)
            expected.forEachIndexed { index, value -> assertSame(value, actual[index], "$path[$index]") }
        }

        isNumber(expected) && isNumber(actual) -> {
            val difference = abs(expected.jsonPrimitive.double - actual.jsonPrimitive.double)
            assertTrue("$path: expected $expected, got $actual", difference < 2e-6)
        }

        else -> assertEquals(path, expected, actual)
    }
}

private fun isNumber(json: JsonElement) = json is JsonPrimitive && !json.isString && json.doubleOrNull != null
