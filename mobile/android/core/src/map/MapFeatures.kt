package com.serviceradar.mobile.core.map

import kotlin.math.max
import kotlin.math.min

/** The rows of one layer as GeoJSON for the layer's source in [mapStyle]. */
class MapFeatures private constructor(
    val geoJson: String,
    /** Null when no row has a position. */
    val bounds: MapBounds?,
) {
    companion object {
        /** The feature property that holds the row number, for a tap. */
        const val ROW = "row"

        /** Rows without a usable position are left out. */
        fun of(layer: MapLayer, rows: MapRows, palette: MapPalette): MapFeatures {
            val features = FeatureWriter(rows, palette)
            when (layer) {
                is MapLayer.Points -> features.points(layer)
                is MapLayer.Labels -> features.labels(layer)
                is MapLayer.Lines -> features.lines(layer)
            }
            return MapFeatures(features.finish(), features.bounds)
        }
    }
}

internal const val COLOR = "color"
internal const val RADIUS = "radius"
internal const val TEXT = "text"

/** Field names are the author's, so sums get names that cannot collide with ours. */
internal fun sumName(index: Int) = "sum$index"

/** Writes the text directly: a tree of JSON objects for 20,000 rows would take several times as long. */
private class FeatureWriter(private val rows: MapRows, private val palette: MapPalette) {
    private val out = StringBuilder("""{"type":"FeatureCollection","features":[""")
    private var empty = true
    private var west = Double.POSITIVE_INFINITY
    private var south = Double.POSITIVE_INFINITY
    private var east = Double.NEGATIVE_INFINITY
    private var north = Double.NEGATIVE_INFINITY

    val bounds: MapBounds?
        get() = if (empty) null else MapBounds(west, south, east, north)

    fun points(layer: MapLayer.Points) {
        for (row in 0 until rows.count) {
            val position = position(layer.position, row) ?: continue
            start(row, layer.fill)
            property(RADIUS).append(layer.radius.radius(layer.radius.field?.let { rows.number(it, row) }))
            layer.cluster?.sums?.forEachIndexed { index, field ->
                property(sumName(index)).append(rows.number(field, row) ?: 0.0)
            }
            point(position)
        }
    }

    fun labels(layer: MapLayer.Labels) {
        for (row in 0 until rows.count) {
            val position = position(layer.position, row) ?: continue
            val text = rows.text(layer.textField, row)
            if (text.isNullOrEmpty()) continue
            start(row, layer.color)
            quoted(property(TEXT), text)
            point(position)
        }
    }

    fun lines(layer: MapLayer.Lines) {
        for (row in 0 until rows.count) {
            val source = position(layer.source, row) ?: continue
            val target = position(layer.target, row) ?: continue
            start(row, layer.color)
            out.append("""},"geometry":{"type":"LineString","coordinates":""")
            var separator = '['
            for (point in linePoints(source, target, layer.curved)) {
                out.append(separator)
                coordinates(point)
                separator = ','
            }
            out.append("]}}")
        }
    }

    fun finish(): String = out.append("]}").toString()

    private fun position(fields: PositionFields, row: Int): MapPosition? {
        val longitude = rows.number(fields.longitude, row) ?: return null
        val latitude = rows.number(fields.latitude, row) ?: return null
        return if (longitude in -180.0..180.0 && latitude in -90.0..90.0) MapPosition(longitude, latitude) else null
    }

    private fun start(row: Int, color: ColorRule) {
        if (!empty) out.append(',')
        empty = false
        out.append("""{"type":"Feature","properties":{"${MapFeatures.ROW}":""").append(row)
        quoted(property(COLOR), color.color(color.field?.let { rows.text(it, row) }, palette))
    }

    private fun property(name: String): StringBuilder = out.append(",\"").append(name).append("\":")

    private fun point(position: MapPosition) {
        out.append("""},"geometry":{"type":"Point","coordinates":""")
        coordinates(position)
        out.append("}}")
    }

    private fun coordinates(position: MapPosition) {
        west = min(west, position.longitude)
        south = min(south, position.latitude)
        east = max(east, position.longitude)
        north = max(north, position.latitude)
        out.append('[').append(position.longitude).append(',').append(position.latitude).append(']')
    }
}

private fun quoted(out: StringBuilder, text: String) {
    out.append('"')
    for (character in text) {
        when {
            character == '"' || character == '\\' -> out.append('\\').append(character)
            character < ' ' -> out.append("\\u").append(character.code.toString(16).padStart(4, '0'))
            else -> out.append(character)
        }
    }
    out.append('"')
}
