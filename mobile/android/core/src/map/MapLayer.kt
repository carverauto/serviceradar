package com.serviceradar.mobile.core.map

import com.serviceradar.mobile.core.string
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** The fields that hold a position. */
data class PositionFields(val longitude: String, val latitude: String)

/** Which zoom levels show a layer; null means no limit. */
data class ZoomRange(val min: Double?, val max: Double?)

data class ClusterRule(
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

    data class Points(
        override val id: String,
        override val zoom: ZoomRange,
        override val sheet: MapSheet?,
        val position: PositionFields,
        val fill: ColorRule,
        val radius: RadiusRule,
        val cluster: ClusterRule?,
    ) : MapLayer

    data class Labels(
        override val id: String,
        override val zoom: ZoomRange,
        override val sheet: MapSheet?,
        val position: PositionFields,
        val textField: String,
        val size: Double,
        val color: ColorRule,
    ) : MapLayer

    data class Lines(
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
        /**
         * Returns null when this app cannot draw the layer: an unknown type, an ID that is not made of letters,
         * digits, - and _, or a required key is missing.
         */
        fun parse(json: JsonObject): MapLayer? {
            val id = json.string("id")?.takeIf(LAYER_ID::matches) ?: return null
            val low = json.within("min_zoom", ZOOM_LIMITS)
            val high = json.within("max_zoom", ZOOM_LIMITS)
            val zoom = if (low != null && high != null && low > high) ZoomRange(high, low) else ZoomRange(low, high)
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
                    size = json.within("size", 8.0..32.0) ?: 12.0,
                    color = ColorRule.parse(json, "color", MapColorName.INK),
                )

                "line", "arc" -> Lines(
                    id,
                    zoom,
                    sheet,
                    source = json.position("source_position") ?: return null,
                    target = json.position("target_position") ?: return null,
                    curved = type == "arc",
                    width = json.within("width", 1.0..16.0) ?: 2.0,
                    color = ColorRule.parse(json, "color", MapColorName.BRAND),
                )

                else -> null
            }
        }

        private fun cluster(json: JsonObject) = ClusterRule(
            radius = json.within("radius_pixels", 8.0..200.0) ?: 50.0,
            disableAtZoom = (json.within("disable_at_zoom", 1.0..MAX_MAP_ZOOM) ?: 7.0).toInt(),
            sums = json.strings("aggregate_fields").orEmpty(),
            fill = MapColor.parse(json["fill_color"]) ?: MapColor.Named(MapColorName.BRAND),
        )

        private val LAYER_ID = Regex("[A-Za-z0-9_-]+")
        private val ZOOM_LIMITS = 0.0..MAX_MAP_ZOOM
    }
}

/** Null when [name] is not a list of strings only. */
internal fun JsonObject.strings(name: String): List<String>? = (this[name] as? JsonArray)?.map {
    (it as? JsonPrimitive)?.takeIf(JsonPrimitive::isString)?.content ?: return null
}

private fun JsonObject.position(name: String): PositionFields? =
    strings(name)?.takeIf { it.size == 2 }?.let { PositionFields(it[0], it[1]) }
