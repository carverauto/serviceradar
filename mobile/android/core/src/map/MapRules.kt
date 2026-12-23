package com.serviceradar.mobile.core.map

import com.serviceradar.mobile.core.boolean
import com.serviceradar.mobile.core.double
import com.serviceradar.mobile.core.string
import kotlin.math.sqrt
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** A colour as a layer gives it: a name, or one value for each theme. */
sealed interface MapColor {
    fun value(palette: MapPalette): String

    data class Named(val name: MapColorName) : MapColor {
        override fun value(palette: MapPalette): String = palette[name]
    }

    data class Themed(val light: String, val dark: String) : MapColor {
        override fun value(palette: MapPalette): String = if (palette.isDark) dark else light
    }

    companion object {
        internal fun parse(json: JsonElement?): MapColor? = when (json) {
            is JsonPrimitive -> MapColorName.entries.find { it.name.lowercase() == json.content }?.let(::Named)

            is JsonObject -> {
                val light = json.string("light")
                val dark = json.string("dark")
                if (light?.matches(HEX_COLOR) == true && dark?.matches(HEX_COLOR) == true) Themed(light, dark) else null
            }

            else -> null
        }
    }
}

/** One colour for every row, or a colour for each value of [field]. */
data class ColorRule(
    val field: String?,
    private val colors: Map<String, MapColor>,
    private val default: MapColor,
) {
    /** [value] is the text of the row's [field]. */
    fun color(value: String?, palette: MapPalette): String = (colors[value] ?: default).value(palette)

    companion object {
        /** Reads [key], or [key]`_field`, [key]`_map` and `default_`[key]. */
        internal fun parse(layer: JsonObject, key: String, fallback: MapColorName): ColorRule {
            val field = layer.string("${key}_field")
                ?: return ColorRule(null, emptyMap(), MapColor.parse(layer[key]) ?: MapColor.Named(fallback))
            val colors = (layer["${key}_map"] as? JsonObject).orEmpty()
                .mapNotNull { (value, color) -> MapColor.parse(color)?.let { value to it } }
                .toMap()
            val default = MapColor.parse(layer["default_$key"]) ?: MapColor.Named(MapColorName.UNKNOWN)
            return ColorRule(field, colors, default)
        }
    }
}

/** One radius for every row, or a radius computed from the number in [field]. In points. */
data class RadiusRule(
    val field: String?,
    private val fixed: Double,
    private val min: Double,
    private val max: Double,
    private val scale: Double,
    private val squareRoot: Boolean,
) {
    fun radius(value: Double?): Double {
        if (field == null) return fixed
        val number = value ?: 0.0
        val size = if (squareRoot) sqrt(maxOf(number, 0.0)) else number
        val radius = size * scale
        return if (radius.isNaN()) min else radius.coerceIn(min, max)
    }

    companion object {
        internal fun parse(layer: JsonObject): RadiusRule {
            val low = layer.within("radius_min", RADIUS_LIMITS) ?: 5.0
            val high = layer.within("radius_max", RADIUS_LIMITS) ?: 24.0
            return RadiusRule(
                field = layer.string("radius_field"),
                fixed = layer.within("radius", RADIUS_LIMITS) ?: 5.0,
                min = minOf(low, high),
                max = maxOf(low, high),
                scale = layer.within("radius_scale", RADIUS_SCALE_LIMITS) ?: 1.0,
                squareRoot = layer.boolean("radius_sqrt") ?: true,
            )
        }
    }
}

/** The radius of a point, in points, as the server's rules allow it. */
private val RADIUS_LIMITS = 1.0..64.0

/** The factor from a row's number to a radius, as the server's rules allow it. */
private val RADIUS_SCALE_LIMITS = 0.0..1_000_000.0

/** The number in [name], moved into [limits] as the server's rules for a mobile view allow it. */
internal fun JsonObject.within(name: String, limits: ClosedFloatingPointRange<Double>): Double? =
    double(name)?.coerceIn(limits)
