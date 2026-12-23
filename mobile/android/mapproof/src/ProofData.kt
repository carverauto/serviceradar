package com.serviceradar.mobile.mapproof

import com.serviceradar.mobile.core.map.MapLayer
import com.serviceradar.mobile.core.map.MapLayerRows
import com.serviceradar.mobile.core.map.MapRows
import java.util.Locale
import java.util.Random
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject

private const val SITES = 20_000

/** Public airports; the invented sites are scattered around them. */
private val AIRPORTS = listOf(
    -73.7789 to 40.6398, -122.375 to 37.619, -87.9048 to 41.9786, -46.4731 to -23.4356, 4.7639 to 52.3086,
    8.5706 to 50.0333, 28.2460 to -26.1392, 55.3644 to 25.2528, 77.1031 to 28.5665, 103.9894 to 1.3502,
    140.3864 to 35.7647, 151.1772 to -33.9461,
)

/** The largest number of points a map layer may hold, once as points and once as labels, over lines and arcs. */
fun proofLayers(seed: Long): List<MapLayerRows> {
    val sites = SiteRows(seed)
    val routes = RouteRows()
    return Json.parseToJsonElement(LAYERS).jsonArray.map {
        val layer = checkNotNull(MapLayer.parse(it.jsonObject))
        MapLayerRows(layer, if (layer is MapLayer.Lines) routes else sites)
    }
}

private class SiteRows(seed: Long) : MapRows {
    private val random = Random(seed)
    private val longitudes = DoubleArray(SITES) { AIRPORTS[it % AIRPORTS.size].first + random.nextGaussian() * 6 }
    private val latitudes = DoubleArray(SITES) { AIRPORTS[it % AIRPORTS.size].second + random.nextGaussian() * 4 }
    private val accessPoints = LongArray(SITES) { 1L + random.nextInt(400) }
    private val down = LongArray(SITES) { if (random.nextInt(10) == 0) 1L + random.nextInt(3) else 0L }

    override val count = SITES

    override fun value(field: String, row: Int): Any? = when (field) {
        "longitude" -> longitudes[row]
        "latitude" -> latitudes[row]
        "name" -> "SITE%05d".format(Locale.ROOT, row)
        "status" -> if (down[row] > 0) "down" else "up"
        "ap_count" -> accessPoints[row]
        "down_count" -> down[row]
        else -> null
    }
}

private class RouteRows : MapRows {
    override val count = AIRPORTS.size - 1

    override fun value(field: String, row: Int): Any? = when (field) {
        "from_longitude" -> AIRPORTS[row].first
        "from_latitude" -> AIRPORTS[row].second
        "to_longitude" -> AIRPORTS[row + 1].first
        "to_latitude" -> AIRPORTS[row + 1].second
        "name" -> "Route $row"
        else -> null
    }
}

/** Keep in step with ProofData.swift. */
private const val LAYERS = """
[
  {"id": "lines", "sheet": {"title_field": "name"}, "type": "line", "color": "muted", "width": 1,
   "source_position": ["from_longitude", "from_latitude"], "target_position": ["to_longitude", "to_latitude"]},
  {"id": "arcs", "sheet": {"title_field": "name"}, "type": "arc", "color": "brand",
   "source_position": ["from_longitude", "from_latitude"], "target_position": ["to_longitude", "to_latitude"]},
  {"id": "sites", "sheet": {"title_field": "name"}, "type": "scatterplot", "position": ["longitude", "latitude"],
   "fill_color_field": "status", "fill_color_map": {"up": "ok", "down": "critical"},
   "radius_field": "ap_count",
   "cluster": {"aggregate_fields": ["ap_count", "down_count"]}},
  {"id": "names", "sheet": {"title_field": "name"}, "type": "text", "position": ["longitude", "latitude"],
   "text_field": "name", "min_zoom": 7}
]
"""
