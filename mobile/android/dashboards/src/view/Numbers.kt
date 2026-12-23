package com.serviceradar.mobile.dashboards.view

import java.math.BigDecimal
import java.math.MathContext
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt

private val DIGITS = MathContext(4)
private val SCALES = listOf(1e12 to "T", 1e9 to "B", 1e6 to "M", 1e3 to "K")

/** A number for an axis or a summary, such as "81.25" or "12.3K". The server formats all others. */
fun numberText(value: Double): String {
    if (value == 0.0) return "0"
    val rounded = BigDecimal(value).round(DIGITS)
    val size = abs(rounded.toDouble())
    if (size < 1e-4 || size >= 1e15) return rounded.stripTrailingZeros().toString()
    val (scale, suffix) = SCALES.firstOrNull { size >= 10_000 && size >= it.first } ?: (1.0 to "")
    return rounded.divide(BigDecimal(scale), DIGITS).stripTrailingZeros().toPlainString() + suffix
}

private val SIZES = listOf("bytes", "kB", "MB", "GB", "TB")

/** A number of bytes, such as "12.5 kB". */
fun sizeText(bytes: Double): String {
    var value = bytes
    var unit = 0
    while (abs(value) >= 1000 && unit < SIZES.lastIndex) {
        value /= 1000
        unit++
    }
    return "${numberText(value)} ${SIZES[unit]}"
}

/** [text] with its [unit], as in "12 Mbps" and "75%". Some servers send the unit in the text too. */
fun withUnit(text: String, unit: String?): String {
    if (unit.isNullOrEmpty()) return text
    val ending = if (unit == "%") unit else " $unit"
    return if (text.endsWith(ending)) text else text + ending
}

/** A value axis with round numbers. All values it was made for lie between its first and last tick. */
internal class ValueAxis private constructor(val ticks: List<Double>) {
    /** Where [value] is, from 0 at the first tick to 1 at the last. */
    fun position(value: Double): Float {
        val (bottom, top) = ticks.first() to ticks.last()
        return ((value - bottom) / (top - bottom)).coerceIn(0.0, 1.0).toFloat()
    }

    companion object {
        private const val STEPS = 3
        private val ROUND = listOf(1.0, 2.0, 2.5, 5.0, 10.0)

        /** Beyond this the arithmetic below would overflow. */
        private const val LARGEST = 1e300
        private const val SMALLEST = 1e-300

        /** With [fromZero] the axis includes 0, which a filled area needs to be honest. */
        fun of(values: List<Double>, fromZero: Boolean): ValueAxis {
            val shown = (if (fromZero) values + 0.0 else values).map { it.coerceIn(-LARGEST, LARGEST) }
            var low = shown.minOrNull() ?: 0.0
            var high = shown.maxOrNull() ?: 0.0
            // One value, or values that a Double hardly tells apart.
            if (high - low <= max(abs(low), abs(high)) * 1e-9) {
                low = min(low, 0.0)
                high = max(high, 0.0)
            }
            if (high - low < SMALLEST) {
                low = 0.0
                high = 1.0
            }
            val step = roundStep((high - low) / STEPS)
            val first = floor(low / step)
            val count = (ceil(high / step) - first).roundToInt()
            return ValueAxis(List(count + 1) { (first + it) * step })
        }

        private fun roundStep(least: Double): Double {
            val magnitude = 10.0.pow(floor(log10(least)))
            return ROUND.map { it * magnitude }.firstOrNull { it >= least } ?: (10 * magnitude)
        }
    }
}
