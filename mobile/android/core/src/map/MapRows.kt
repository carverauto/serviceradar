package com.serviceradar.mobile.core.map

import java.math.BigDecimal
import kotlin.math.abs

/** The rows of one map layer. */
interface MapRows {
    val count: Int

    /** A Boolean, Long, Double or String, or null when the value or the whole column is missing. */
    fun value(field: String, row: Int): Any?
}

/** The rows of a layer that has none, or none yet. */
object NoRows : MapRows {
    override val count = 0

    override fun value(field: String, row: Int): Any? = null
}

/** A finite number, or null. */
internal fun MapRows.number(field: String, row: Int): Double? =
    (value(field, row) as? Number)?.toDouble()?.takeIf { it.isFinite() }

/** The value as an author writes it in a colour map: `up`, `true`, `12`, `0.00015`. Null when it is not finite. */
fun MapRows.text(field: String, row: Int): String? = when (val value = value(field, row)) {
    is Double -> when {
        !value.isFinite() -> null

        value % 1.0 == 0.0 && abs(value) < 1e18 -> value.toLong().toString()

        // Without the exponent that Kotlin writes for small and large numbers.
        else -> BigDecimal(value.toString()).stripTrailingZeros().toPlainString()
    }

    else -> value?.toString()
}
