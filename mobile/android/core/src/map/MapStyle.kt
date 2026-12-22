package com.serviceradar.mobile.core.map

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** The closest zoom level the map allows. */
const val MAX_MAP_ZOOM = 22.0

/** The style layer with the clusters of this layer, or null when it has none. */
internal val MapLayer.clusterLayerId: String?
    get() = if ((this as? MapLayer.Points)?.cluster != null) "$id:clusters" else null

/**
 * A MapLibre style that draws [layers] over the country outline.
 *
 * Each layer has a source and a style layer with its own ID. The sources start empty and are filled with
 * [MapFeatures]. The names of everything else contain a colon, which layer IDs cannot.
 *
 * [assets] is the address of the bundled files of mobile/map, and [tiles] that of a background map with 256 pixels
 * for each tile, as in `https://tiles.example.com/{z}/{x}/{y}.png`. The outline stays below the tiles, for when they
 * cannot be loaded.
 */
fun mapStyle(layers: List<MapLayer>, palette: MapPalette, tiles: String?, assets: String): String = json(
    mapOf(
        "version" to 8,
        "glyphs" to "$assets/glyphs/{fontstack}/{range}.pbf",
        "sources" to
            mapOf("map:countries" to mapOf("type" to "geojson", "data" to "$assets/countries.geojson")) +
            tiles?.let { mapOf("map:tiles" to tileSource(it)) }.orEmpty() +
            layers.associate { it.id to source(it) },
        "layers" to
            outline(palette) + listOfNotNull(TILES.takeIf { tiles != null }) +
            layers.flatMap { styleLayers(it, palette) },
    ),
).toString()

private val TILES = mapOf("id" to "map:tiles", "type" to "raster", "source" to "map:tiles")

private fun tileSource(address: String) = mapOf("type" to "raster", "tiles" to listOf(address), "tileSize" to 256)

private fun outline(palette: MapPalette) = listOf(
    mapOf(
        "id" to "map:sea",
        "type" to "background",
        "paint" to mapOf("background-color" to palette.subtle),
    ),
    mapOf(
        "id" to "map:land",
        "type" to "fill",
        "source" to "map:countries",
        "paint" to mapOf("fill-color" to palette.surface),
    ),
    mapOf(
        "id" to "map:borders",
        "type" to "line",
        "source" to "map:countries",
        "paint" to mapOf("line-color" to palette.outline, "line-width" to 0.5),
    ),
)

private fun source(layer: MapLayer): Map<String, Any> {
    val empty = mapOf(
        "type" to "geojson",
        "data" to mapOf("type" to "FeatureCollection", "features" to emptyList<Any>()),
    )
    val cluster = (layer as? MapLayer.Points)?.cluster ?: return empty
    return empty + mapOf(
        "cluster" to true,
        "clusterRadius" to cluster.radius,
        "clusterMaxZoom" to cluster.disableAtZoom - 1,
        // A source is not divided further than this, so clusters could not split beyond it.
        "maxzoom" to maxOf(18, cluster.disableAtZoom),
        "clusterProperties" to cluster.sums.indices.associate { sumName(it) to listOf("+", get(sumName(it))) },
    )
}

private fun styleLayers(layer: MapLayer, palette: MapPalette): List<Map<String, Any>> = when (layer) {
    is MapLayer.Points -> {
        val points = styleLayer(layer, layer.id, "circle") + mapOf(
            "paint" to mapOf("circle-radius" to get(RADIUS), "circle-color" to get(COLOR)) + rim(palette),
        )
        val cluster = layer.cluster
        if (cluster == null) {
            listOf(points)
        } else {
            listOf(points + mapOf("filter" to listOf("!", IS_CLUSTER))) + clusterLayers(layer, cluster, palette)
        }
    }

    is MapLayer.Labels -> listOf(
        styleLayer(layer, layer.id, "symbol") + mapOf(
            "layout" to text(get(TEXT), layer.size) + mapOf(
                "text-anchor" to "bottom",
                // In units of the text size. Leaves room for a point at the same place.
                "text-offset" to listOf(0, -16 / layer.size),
            ),
            "paint" to textPaint(get(COLOR), palette),
        ),
    )

    is MapLayer.Lines -> listOf(
        styleLayer(layer, layer.id, "line") + mapOf(
            "layout" to mapOf("line-cap" to "round", "line-join" to "round"),
            "paint" to mapOf("line-color" to get(COLOR), "line-width" to layer.width),
        ),
    )
}

/** The circle, the number of points inside it and the sums below it. */
private fun clusterLayers(layer: MapLayer.Points, cluster: ClusterRule, palette: MapPalette): List<Map<String, Any>> {
    val fill = cluster.fill.value(palette)
    val circle = styleLayer(layer, "${layer.id}:clusters", "circle") + mapOf(
        "filter" to IS_CLUSTER,
        "paint" to mapOf("circle-radius" to bySize(16, 20, 26), "circle-color" to fill) + rim(palette),
    )
    val count = styleLayer(layer, "${layer.id}:counts", "symbol") + mapOf(
        "filter" to IS_CLUSTER,
        "layout" to text(get("point_count_abbreviated"), 12.0) + ALWAYS_SHOWN,
        "paint" to mapOf("text-color" to palette.textOn(fill)),
    )
    if (cluster.sums.isEmpty()) return listOf(circle, count)

    val lines = cluster.sums.flatMapIndexed { index, field ->
        listOf(
            (if (index == 0) "" else "\n") + field.replace('_', ' ') + " ",
            listOf("number-format", get(sumName(index)), mapOf("max-fraction-digits" to 1)),
        )
    }
    val sums = styleLayer(layer, "${layer.id}:sums", "symbol") + mapOf(
        "filter" to IS_CLUSTER,
        // They give way to the names and sums around them. A closer look shows them.
        "layout" to text(listOf("concat") + lines, 10.0) + mapOf(
            "text-anchor" to "top",
            "text-offset" to bySize(below(16), below(20), below(26)),
        ),
        "paint" to textPaint(palette.ink, palette),
    )
    return listOf(circle, count, sums)
}

private fun styleLayer(layer: MapLayer, id: String, type: String): Map<String, Any> = buildMap {
    put("id", id)
    put("type", type)
    put("source", layer.id)
    layer.zoom.min?.let { put("minzoom", it) }
    // MapLibre hides a layer at its maxzoom, the contract only beyond it. That matters where the map ends.
    layer.zoom.max?.takeIf { it < MAX_MAP_ZOOM }?.let { put("maxzoom", it) }
}

private val IS_CLUSTER = listOf("has", "point_count")
private val ALWAYS_SHOWN = mapOf("text-allow-overlap" to true, "text-ignore-placement" to true)

private fun get(property: String) = listOf("get", property)

private fun bySize(small: Any, medium: Any, large: Any) =
    listOf("step", get("point_count"), small, 100, medium, 1000, large)

/** Below a circle with this radius, in units of the text size, which is 10. */
private fun below(radius: Int) = listOf("literal", listOf(0, (radius + 2) / 10.0))

private fun rim(palette: MapPalette) = mapOf("circle-stroke-width" to 1, "circle-stroke-color" to palette.surface)

private fun text(content: Any, size: Double): Map<String, Any> =
    mapOf("text-field" to content, "text-font" to listOf("NotoSans-Regular"), "text-size" to size)

private fun textPaint(color: Any, palette: MapPalette) =
    mapOf("text-color" to color, "text-halo-color" to palette.surface, "text-halo-width" to 1.5)

private fun json(value: Any): JsonElement = when (value) {
    is Map<*, *> -> JsonObject(value.entries.associate { (name, item) -> name as String to json(item!!) })
    is List<*> -> JsonArray(value.map { json(it!!) })
    is Number -> JsonPrimitive(value)
    is Boolean -> JsonPrimitive(value)
    else -> JsonPrimitive(value as String)
}
