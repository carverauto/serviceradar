package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.map.MapDrawing
import com.serviceradar.mobile.core.map.MapFeatures
import com.serviceradar.mobile.core.map.MapLayer
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.MapPalette
import com.serviceradar.mobile.core.map.MapRows
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class MapDrawingTest {
    @Test
    fun onlyLayersWithNewRowsAreWorkedOutAgain() {
        val sites = rows("sites")
        val before = drawing(listOf(sites, rows("links")), MapPalette.Light, null)
        val after = drawing(listOf(sites, rows("links")), MapPalette.Light, before)
        assertSame(before.layers[0], after.layers[0])
        assertNotSame(before.layers[1], after.layers[1])
    }

    @Test
    fun aThemeChangeRecoloursEveryLayer() {
        val sites = rows("sites")
        val before = drawing(listOf(sites), MapPalette.Light, null)
        val after = drawing(listOf(sites), MapPalette.Dark, before)
        assertTrue(MapPalette.Dark.brand in after.layers[0].features.geoJson)
    }

    @Test
    fun valuesThatAreNotNumbersAreNeitherShownNorSummed() {
        val layers = listOf(
            """{"id": "names", "type": "text", "position": ["x", "y"], "text_field": "value"}""",
            """{"id": "sites", "type": "scatterplot", "position": ["value", "y"]}""",
            """{"id": "sums", "type": "scatterplot", "position": ["x", "y"], "radius_field": "value",
                "cluster": {"aggregate_fields": ["value"]}}""",
        ).map { checkNotNull(MapLayer.parse(Json.parseToJsonElement(it).jsonObject)) }
        for (value in listOf(Double.NaN, Double.POSITIVE_INFINITY, Double.NEGATIVE_INFINITY)) {
            val rows = object : MapRows {
                override val count = 1

                override fun value(field: String, row: Int): Any = if (field == "value") value else 8.0
            }
            val (names, sites, sums) = layers.map { MapFeatures.of(it, rows, MapPalette.Light) }
            assertNull(names.bounds)
            assertNull(sites.bounds)
            assertTrue(sums.geoJson, "\"radius\":5.0,\"sum0\":0.0}" in sums.geoJson)
        }
    }

    private fun drawing(layers: List<MapLayerRows>, palette: MapPalette, previous: MapDrawing?) =
        MapDrawing.of(layers, palette, "asset://map", previous)

    private fun rows(id: String): MapLayerRows {
        val layer = """{"id": "$id", "type": "scatterplot", "position": ["x", "y"], "fill_color": "brand"}"""
        return MapLayerRows(checkNotNull(MapLayer.parse(Json.parseToJsonElement(layer).jsonObject)), OneRow)
    }

    private object OneRow : MapRows {
        override val count = 1

        override fun value(field: String, row: Int): Any = 8.0
    }
}
