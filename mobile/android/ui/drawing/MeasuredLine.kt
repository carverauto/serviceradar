package com.serviceradar.mobile.ui.drawing

import java.time.Duration
import java.time.Instant
import kotlin.math.abs

/** One measurement. Without a value there was no answer, and the line has a gap. */
data class Sample(val at: Instant, val value: Double?) {
    internal val known: Double? get() = value?.takeIf { it.isFinite() }
}

/** A limit of an alert. Values on its [side] are a fault, such as a full disk above and a low battery below. */
data class Limit(val value: Double, val side: Side = Side.ABOVE) {
    enum class Side { ABOVE, BELOW }

    internal fun isBeyond(other: Double) = if (side == Side.ABOVE) other > value else other < value
}

/** A point of a drawing, as parts of its width and of its height from the top. */
data class Place(val x: Float, val y: Float)

/**
 * A line in parts: a gap divides it, and so does each crossing of the limit. [last] is the last value, when it is at
 * the end of the time.
 */
class MeasuredLine private constructor(val runs: List<Run>, val last: Place?) {
    /** Beyond the limit the line is drawn thicker and in amber. */
    data class Run(val places: List<Place>, val isBeyond: Boolean)

    companion object {
        /** [range] is the lowest and the highest value of the drawing. */
        internal fun of(
            samples: List<Sample>,
            window: TimeWindow,
            range: ClosedFloatingPointRange<Double>,
            limit: Limit?,
        ): MeasuredLine {
            fun place(at: Instant, value: Double) = Place(window.place(at), range.placeOf(value).coerceIn(0f, 1f))
            val runs = mutableListOf<Run>()
            var places = mutableListOf<Place>()
            var before: Pair<Instant, Double>? = null
            fun isBeyond(value: Double) = limit?.isBeyond(value) ?: false
            fun end(isBeyond: Boolean) {
                if (places.isNotEmpty()) runs += Run(places, isBeyond)
                places = mutableListOf()
            }
            for (sample in samples.filter { it.at >= window.start && it.at <= window.now }) {
                val last = before
                val value = sample.known
                if (value == null) {
                    last?.let { end(isBeyond(it.second)) }
                    before = null
                    continue
                }
                if (last != null && limit != null && isBeyond(last.second) != isBeyond(value)) {
                    val part = (limit.value - last.second) / (value - last.second)
                    val time = Duration.ofMillis((part * Duration.between(last.first, sample.at).toMillis()).toLong())
                    val crossing = place(last.first + time, limit.value)
                    places += crossing
                    end(isBeyond(last.second))
                    places += crossing
                }
                places += place(sample.at, value)
                before = sample.at to value
            }
            before?.let { end(isBeyond(it.second)) }
            return MeasuredLine(runs, before?.let { runs.last().places.last() })
        }

        /** A small line without an axis. The limit is part of its range. */
        fun small(samples: List<Sample>, limit: Limit?): MeasuredLine {
            val start = samples.firstOrNull()?.at ?: Instant.EPOCH
            return of(samples, TimeWindow(start, samples.lastOrNull()?.at ?: start), smallRange(samples, limit), limit)
        }

        /** The height of the limit in a small line. */
        fun smallLimitPlace(samples: List<Sample>, limit: Limit): Float =
            smallRange(samples, limit).placeOf(limit.value)

        private fun smallRange(samples: List<Sample>, limit: Limit?): ClosedFloatingPointRange<Double> {
            val all = samples.mapNotNull { it.known } + listOfNotNull(limit?.value)
            val low = all.minOrNull() ?: 0.0
            val high = all.maxOrNull() ?: 1.0
            // A steady value is a line in the middle.
            val space = if (high > low) (high - low) * 0.06 else maxOf(1.0, abs(high) * 0.1)
            return low - space..high + space
        }
    }
}

internal fun ClosedFloatingPointRange<Double>.placeOf(value: Double): Float =
    (1 - (value - start) / (endInclusive - start)).toFloat()
