package com.serviceradar.mobile.core.map

import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

/** The colour names a map layer may use. */
enum class MapColorName { OK, WARNING, CRITICAL, UNKNOWN, BRAND, INK, MUTED }

/**
 * The colours of one theme, as `#rrggbb`.
 *
 * The names are those of mobile/design/tokens.json; a status name stands for its foreground colour. The app makes
 * its palettes from the generated tokens. [Light] and [Dark] are for MapProof and the shared cases.
 */
data class MapPalette(
    val isDark: Boolean,
    val ok: String,
    val warning: String,
    val critical: String,
    val unknown: String,
    val brand: String,
    val onBrand: String,
    val ink: String,
    val muted: String,
    val surface: String,
    val subtle: String,
    val outline: String,
) {
    operator fun get(name: MapColorName): String = when (name) {
        MapColorName.OK -> ok
        MapColorName.WARNING -> warning
        MapColorName.CRITICAL -> critical
        MapColorName.UNKNOWN -> unknown
        MapColorName.BRAND -> brand
        MapColorName.INK -> ink
        MapColorName.MUTED -> muted
    }

    /** The colour for text on [fill]: whichever of the light and the dark text colour stands out more. */
    fun textOn(fill: String): String = if (contrast(onBrand, fill) >= contrast(ink, fill)) onBrand else ink

    companion object {
        val Light = MapPalette(
            isDark = false,
            ok = "#0a7043",
            warning = "#8a5300",
            critical = "#c23b42",
            unknown = "#5d6977",
            brand = "#076b3e",
            onBrand = "#f8fffb",
            ink = "#0b1720",
            muted = "#5d6977",
            surface = "#fcfdfd",
            subtle = "#eff4f1",
            outline = "#74877e",
        )

        val Dark = MapPalette(
            isDark = true,
            ok = "#74dfa6",
            warning = "#f1ca78",
            critical = "#f2666b",
            unknown = "#aab8b2",
            brand = "#3ecf87",
            onBrand = "#062b1a",
            ink = "#edf5f1",
            muted = "#aab8b2",
            surface = "#10191d",
            subtle = "#17252a",
            outline = "#6d8077",
        )
    }
}

/** The WCAG 2 contrast ratio. */
private fun contrast(first: String, second: String): Double {
    val a = luminance(first)
    val b = luminance(second)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

/** Black for anything that is not `#rrggbb`. */
private fun luminance(color: String): Double {
    val rgb = if (color.matches(HEX_COLOR)) color.substring(1).toInt(16) else 0
    fun channel(shift: Int): Double {
        val value = (rgb shr shift and 0xFF) / 255.0
        return if (value <= 0.04045) value / 12.92 else ((value + 0.055) / 1.055).pow(2.4)
    }
    return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
}

/** A colour as `#rrggbb`. */
internal val HEX_COLOR = Regex("#[0-9a-fA-F]{6}")
