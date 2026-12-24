package com.serviceradar.mobile.core.map

import kotlin.math.PI
import kotlin.math.atan
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.round
import kotlin.math.tan

/** Degrees. The end of a line across the antimeridian has a longitude beyond 180. */
data class MapPosition(val longitude: Double, val latitude: Double)

/** Where a map starts when it is not fitted to its data. */
data class MapCamera(val longitude: Double, val latitude: Double, val zoom: Double)

data class MapBounds(val west: Double, val south: Double, val east: Double, val north: Double) {
    companion object {
        /** About the size of a city, so that one site does not fill the map with an empty street corner. */
        private const val SMALLEST_SPAN = 0.1

        /** The area that shows everything, or null when there is nothing to show. */
        fun around(all: List<MapBounds>): MapBounds? {
            if (all.isEmpty()) return null
            val west = all.minOf { it.west }
            val south = all.minOf { it.south }
            val east = all.maxOf { it.east }
            val north = all.maxOf { it.north }
            val sideways = max(0.0, SMALLEST_SPAN - (east - west)) / 2
            val upwards = max(0.0, SMALLEST_SPAN - (north - south)) / 2
            return MapBounds(west - sideways, max(-90.0, south - upwards), east + sideways, min(90.0, north + upwards))
        }
    }
}

/** The points of a line or an arc from [source] to [target], the short way around the world. */
fun linePoints(source: MapPosition, target: MapPosition, curved: Boolean): List<MapPosition> {
    val difference = target.longitude - source.longitude
    val turn = when {
        difference > 180 -> -360
        difference < -180 -> 360
        else -> 0
    }
    val end = MapPosition(target.longitude + turn, target.latitude)
    return if (curved) arc(source, end) else listOf(source, end)
}

private const val ARC_SEGMENTS = 24

/** How far the control point is from the middle, as a part of the arc's length. The arc rises half as far. */
private const val ARC_BEND = 0.4

/**
 * A quadratic curve on the Web Mercator map that bends to the left of the way from [source] to [target], so that
 * two arcs between the same places in opposite directions do not cover each other.
 */
private fun arc(source: MapPosition, target: MapPosition): List<MapPosition> {
    val x0 = source.longitude / 360
    val y0 = mercator(source.latitude)
    val x1 = target.longitude / 360
    val y1 = mercator(target.latitude)
    val controlX = (x0 + x1) / 2 - ARC_BEND * (y1 - y0)
    val controlY = (y0 + y1) / 2 + ARC_BEND * (x1 - x0)
    return (0..ARC_SEGMENTS).map { step ->
        val t = step.toDouble() / ARC_SEGMENTS
        val a = (1 - t) * (1 - t)
        val b = 2 * (1 - t) * t
        val c = t * t
        MapPosition(
            longitude = shortened((a * x0 + b * controlX + c * x1) * 360),
            latitude = shortened(latitude(a * y0 + b * controlY + c * y1)),
        )
    }
}

/** The northernmost latitude of a square Web Mercator map. */
private const val MERCATOR_EDGE = 85.051129

private fun mercator(latitude: Double): Double =
    ln(tan(PI / 4 + latitude.coerceIn(-MERCATOR_EDGE, MERCATOR_EDGE) * PI / 360)) / (2 * PI)

private fun latitude(y: Double): Double = atan(exp(y * 2 * PI)) * 360 / PI - 90

/** Six decimals are 0.1 m; more would only make 20,000 arcs slower to load. */
private fun shortened(degrees: Double): Double = round(degrees * 1e6) / 1e6
