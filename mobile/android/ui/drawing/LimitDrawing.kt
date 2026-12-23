package com.serviceradar.mobile.ui.drawing

import java.time.Instant
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.log10
import kotlin.math.pow

/** The measurement of an alert over time, with its limit. */
class LimitDrawing private constructor(
    val window: TimeWindow,
    val grid: List<GridLine>,
    val line: MeasuredLine,
    val limitPlace: Float?,
    /** When the value went beyond the limit, if it has been there since. */
    val beyondSince: Instant?,
    /** Then nobody knows how long it was there before. */
    private val isBeyondFromStart: Boolean,
    private val last: Double,
    private val limit: Limit?,
) {
    data class GridLine(val value: Double, val place: Float)

    /** "Limit 85%" */
    fun limitText(value: (Double) -> String): String? = limit?.let { "Limit ${value(it.value)}" }

    /** "07:15 or longer" when it was beyond the limit at the first measurement already. */
    private fun sinceText(time: (Instant) -> String): String? =
        beyondSince?.let { time(it) + if (isBeyondFromStart) " or longer" else "" }

    /** [end] is the time of the last value, for something that is over. */
    fun sentence(value: (Double) -> String, time: (Instant) -> String, end: String = "now"): String {
        val now = "${if (end == "now") "Now" else "At $end"} ${value(last)}"
        if (limit == null) return "$now."
        val side = if (limit.side == Limit.Side.ABOVE) "above" else "below"
        return if (beyondSince != null) {
            "$now, $side the limit of ${value(limit.value)} since ${sinceText(time)}."
        } else {
            "$now, not $side the limit of ${value(limit.value)}."
        }
    }

    companion object {
        /** Null without a value. It begins at [start], or with the first value. A drawing with a ground [hasZero]. */
        fun of(
            samples: List<Sample>,
            limit: Limit?,
            now: Instant,
            start: Instant? = null,
            hasZero: Boolean = false,
        ): LimitDrawing? {
            val known = samples.filter { it.known != null && it.at <= now }.sortedBy { it.at }
            val values = known.mapNotNull { it.known }
            if (values.isEmpty()) return null
            val all = values + listOfNotNull(limit?.value, 0.0.takeIf { hasZero })
            val window = TimeWindow(start ?: known.first().at, now)
            val lines = roundValues(all.min(), all.max())
            val range = lines.first()..lines.last()
            val beyond = limit?.let { known.takeLastWhile { sample -> it.isBeyond(sample.known ?: it.value) } }
            return LimitDrawing(
                window,
                lines.map { GridLine(it, range.placeOf(it)) },
                MeasuredLine.of(samples.sortedBy { it.at }, window, range, limit),
                limit?.let { range.placeOf(it.value) },
                beyond?.firstOrNull()?.at,
                isBeyondFromStart = beyond?.size == known.size,
                values.last(),
                limit,
            )
        }

        /** Two to five round values around all of them. */
        private fun roundValues(low: Double, high: Double): List<Double> {
            val span = if (high > low) high - low else maxOf(1.0, abs(high) * 0.2)
            val power = 10.0.pow(floor(log10(span / 3)))
            val step = listOf(1, 2, 5, 10).map { it * power }.firstOrNull { it >= span / 3 } ?: (10 * power)
            val from = floor(low / step).toLong()
            val to = maxOf(from + 1, ceil(high / step).toLong())
            return (from..to).map { it * step }
        }
    }
}
