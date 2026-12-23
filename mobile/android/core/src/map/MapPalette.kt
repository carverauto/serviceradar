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
class MapPalette(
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
    val land: String,
    val border: String,
    val sea: String,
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
            ok = "#08683f",
            warning = "#7e4e00",
            critical = "#b4232f",
            unknown = "#4a5d62",
            brand = "#08683f",
            onBrand = "#ffffff",
            ink = "#0c1d22",
            muted = "#4a5d62",
            surface = "#fcfdfd",
            land = "#f7faf9",
            border = "#c2cfd0",
            sea = "#d5e2e4",
        )

        val Dark = MapPalette(
            isDark = true,
            ok = "#5ad69b",
            warning = "#f2c266",
            critical = "#ff8f8c",
            unknown = "#a6b9ba",
            brand = "#5ad69b",
            onBrand = "#06291a",
            ink = "#eaf2f0",
            muted = "#a6b9ba",
            surface = "#17272d",
            land = "#22383f",
            border = "#3a5660",
            sea = "#0e1d23",
        )
    }
}

/** The WCAG 2 contrast ratio. */
private fun contrast(first: String, second: String): Double {
    val a = luminance(first)
    val b = luminance(second)
    return (max(a, b) + 0.05) / (min(a, b) + 0.05)
}

private fun luminance(color: String): Double {
    fun channel(start: Int): Double {
        val value = color.substring(start, start + 2).toInt(16) / 255.0
        return if (value <= 0.04045) value / 12.92 else ((value + 0.055) / 1.055).pow(2.4)
    }
    return 0.2126 * channel(1) + 0.7152 * channel(3) + 0.0722 * channel(5)
}
