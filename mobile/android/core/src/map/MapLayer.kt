package com.serviceradar.mobile.core.map

import com.serviceradar.mobile.core.string
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** The fields that hold a position. */
data class PositionFields(val longitude: String, val latitude: String)

/** Which zoom levels show a layer; null means no limit. */
data class ZoomRange(val min: Double?, val max: Double?)

class ClusterRule(
    val radius: Double,
    /** From this zoom level on, every point is drawn by itself. */
    val disableAtZoom: Int,
    val sums: List<String>,
    val fill: MapColor,
)

/** A layer of a map panel, as the mobile API describes it. */
sealed interface MapLayer {
    val id: String
    val zoom: ZoomRange

    /** Null when the author names no details for a row. */
    val sheet: MapSheet?

    class Points(
        override val id: String,
        override val zoom: ZoomRange,
        override val sheet: MapSheet?,
        val position: PositionFields,
        val fill: ColorRule,
        val radius: RadiusRule,
        val cluster: ClusterRule?,
    ) : MapLayer

    class Labels(
        override val id: String,
        override val zoom: ZoomRange,
        override val sheet: MapSheet?,
        val position: PositionFields,
        val textField: String,
        val size: Double,
        val color: ColorRule,
    ) : MapLayer

    class Lines(
        override val id: String,
        override val zoom: ZoomRange,
        override val sheet: MapSheet?,
        val source: PositionFields,
        val target: PositionFields,
        val curved: Boolean,
        val width: Double,
        val color: ColorRule,
    ) : MapLayer

    companion object {
        /** Returns null when this app cannot draw the layer: an unknown type, or a required key is missing. */
        fun parse(json: JsonObject): MapLayer? {
            val id = json.string("id") ?: return null
            val zoom = ZoomRange(json.number("min_zoom"), json.number("max_zoom"))
            val sheet = (json["sheet"] as? JsonObject)?.let(MapSheet::parse)
            return when (val type = json.string("type")) {
                "scatterplot" -> Points(
                    id,
                    zoom,
                    sheet,
                    position = json.position("position") ?: return null,
                    fill = ColorRule.parse(json, "fill_color", MapColorName.BRAND),
                    radius = RadiusRule.parse(json),
                    cluster = (json["cluster"] as? JsonObject)?.let(::cluster),
                )

                "text" -> Labels(
                    id,
                    zoom,
                    sheet,
                    position = json.position("position") ?: return null,
                    textField = json.string("text_field") ?: return null,
                    size = (json.number("size") ?: 12.0).coerceIn(8.0, 32.0),
                    color = ColorRule.parse(json, "color", MapColorName.INK),
                )

                "line", "arc" -> Lines(
                    id,
                    zoom,
                    sheet,
                    source = json.position("source_position") ?: return null,
                    target = json.position("target_position") ?: return null,
                    curved = type == "arc",
                    width = json.number("width") ?: 2.0,
                    color = ColorRule.parse(json, "color", MapColorName.BRAND),
                )

                else -> null
            }
        }

        private fun cluster(json: JsonObject) = ClusterRule(
            radius = json.number("radius_pixels") ?: 50.0,
            disableAtZoom = (json.number("disable_at_zoom") ?: 7.0).coerceIn(1.0, MAX_MAP_ZOOM).toInt(),
            sums = json.strings("aggregate_fields").orEmpty(),
            fill = MapColor.parse(json["fill_color"]) ?: MapColor.Named(MapColorName.BRAND),
        )
    }
}

internal fun JsonObject.strings(name: String): List<String>? =
    (this[name] as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.takeIf(JsonPrimitive::isString)?.content }

private fun JsonObject.position(name: String): PositionFields? =
    strings(name)?.takeIf { it.size == 2 }?.let { PositionFields(it[0], it[1]) }
