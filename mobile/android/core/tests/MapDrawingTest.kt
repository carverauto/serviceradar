package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.map.MapDrawer
import com.serviceradar.mobile.core.map.MapDrawing
import com.serviceradar.mobile.core.map.MapFeatures
import com.serviceradar.mobile.core.map.MapLayer
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.MapPalette
import com.serviceradar.mobile.core.map.MapRows
import com.serviceradar.mobile.core.map.tapTargets
import java.util.concurrent.CountDownLatch
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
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
    fun anEqualPaletteKeepsTheLayers() {
        val sites = rows("sites")
        val before = drawing(listOf(sites), MapPalette.Light, null)
        val after = drawing(listOf(sites), MapPalette.Light.copy(), before)
        assertSame(before.layers[0], after.layers[0])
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

    @Test
    fun aDrawingWaitsForTheOneBeforeAndTakesOverItsLayers() = runBlocking {
        val drawer = MapDrawer(Dispatchers.Default)
        val slow = SlowRow()
        val sites = rows("sites", slow)
        val first = launch(Dispatchers.Default) { drawer.draw(listOf(sites), MapPalette.Light, null, "") }
        slow.started.await()
        // The next layer arrives. Nobody waits for the first drawing any more, but it cannot be stopped.
        first.cancel()
        val second = async(Dispatchers.Default) {
            drawer.draw(listOf(sites, rows("links")), MapPalette.Light, null, "")
        }
        // Long enough for a second drawing of the same rows to begin.
        delay(100)
        slow.mayGoOn.countDown()
        assertEquals(listOf("sites", "links"), second.await().layers.map { it.source.layer.id })
        assertEquals("the rows were read once", 1, slow.reads.get())
    }

    @Test
    fun aTapGoesThroughLayersWithoutDetails() {
        val sheet = """"sheet": {"title_field": "name"}"""
        val layers = listOf(
            """{"id": "links", "type": "line", "source_position": ["x", "y"], "target_position": ["x", "y"], $sheet}""",
            """{"id": "groups", "type": "scatterplot", "position": ["x", "y"], "cluster": {}}""",
            """{"id": "sites", "type": "scatterplot", "position": ["x", "y"], "cluster": {}, $sheet}""",
            """{"id": "names", "type": "text", "position": ["x", "y"], "text_field": "name"}""",
        ).map { MapLayerRows(checkNotNull(MapLayer.parse(Json.parseToJsonElement(it).jsonObject)), OneRow) }
        val targets = drawing(layers, MapPalette.Light, null).tapTargets
        assertEquals(
            listOf("sites:clusters" to true, "sites" to false, "groups:clusters" to true, "links" to false),
            targets.map { it.styleLayerId to it.isCluster },
        )
        assertSame(layers[2], targets.first().source)
    }

    private fun drawing(layers: List<MapLayerRows>, palette: MapPalette, previous: MapDrawing?) =
        MapDrawing.of(layers, palette, null, "asset://map", previous)

    private fun rows(id: String, rows: MapRows = OneRow): MapLayerRows {
        val layer = """{"id": "$id", "type": "scatterplot", "position": ["x", "y"], "fill_color": "brand"}"""
        return MapLayerRows(checkNotNull(MapLayer.parse(Json.parseToJsonElement(layer).jsonObject)), rows)
    }

    private object OneRow : MapRows {
        override val count = 1

        override fun value(field: String, row: Int): Any = 8.0
    }

    /** Reading it takes until the test lets it go on. */
    private class SlowRow : MapRows {
        val started = CompletableDeferred<Unit>()
        val mayGoOn = CountDownLatch(1)
        val reads = AtomicInteger()

        override val count = 1

        override fun value(field: String, row: Int): Any {
            if (field == "x") reads.incrementAndGet()
            started.complete(Unit)
            mayGoOn.await()
            return 8.0
        }
    }
}
