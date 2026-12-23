package com.serviceradar.mobile.ui.drawing

import java.time.Duration
import java.time.Instant

/**
 * One measure of an alert. A measure without data has no lane at all.
 *
 * [value] is what it is now, such as "none for 17 min" or "12 of 31". It is red when it [isFault]. [before] is what it
 * was before the failure, such as "410".
 */
data class ScoreLane(
    val name: String,
    val value: String,
    val values: Values,
    val isFault: Boolean = false,
    val before: String? = null,
) {
    sealed interface Values {
        /** Reply times. They stop at [lastReply] when the device does not answer any more. */
        data class Replies(val samples: List<Sample>, val lastReply: Instant?) : Values

        /** Devices that went offline, which add up. */
        data class Failures(val steps: List<FailureStep>) : Values

        data class Amounts(val samples: List<Sample>) : Values

        /** Counts, each for the time from its start to that of the next. */
        data class Counts(val steps: List<FailureStep>, val every: Duration) : Values
    }

    internal val sentence: String get() = if (before == null) "$name: $value." else "$name: $before, then $value."
}

/** The measures of an alert below each other on one axis of time. */
class TimeScore private constructor(
    val lanes: List<Lane>,
    val window: TimeWindow,
    val failedAt: Instant,
    val earlier: Earlier?,
) {
    data class CountBar(val start: Float, val end: Float, val height: Float, val isAfterFailure: Boolean)

    sealed interface Shape {
        /** [end] is where the last reply was, when none came after it. */
        data class Line(val runs: List<MeasuredLine.Run>, val end: Place?) : Shape

        data class Steps(val places: List<Place>) : Shape

        data class Area(val runs: List<MeasuredLine.Run>) : Shape

        data class Bars(val bars: List<CountBar>) : Shape
    }

    data class Lane(val lane: ScoreLane, val shape: Shape, val height: Int)

    /** Something that happened earlier, such as "power lost". */
    data class Earlier(val at: Instant, val what: String)

    fun sentence(time: (Instant) -> String): String {
        val before = earlier?.let { "${time(it.at)} ${it.what}. " }.orEmpty()
        return "${before}Since ${time(failedAt)}: " + lanes.joinToString(" ") { it.lane.sentence }
    }

    companion object {
        /** There is room for no more. */
        const val MOST_LANES = 4

        /** A bar of the full height stands for so many at least, because one single error is no big thing. */
        private const val FULL_HEIGHT = 5

        /** Null when no lane has data. */
        fun of(
            lanes: List<ScoreLane>,
            start: Instant,
            failedAt: Instant,
            now: Instant,
            earlier: Earlier? = null,
        ): TimeScore? {
            val window = TimeWindow(minOf(start, failedAt), now)
            val drawn = lanes.mapNotNull { lane(it, window, failedAt) }.take(MOST_LANES)
            if (drawn.isEmpty()) return null
            return TimeScore(drawn, window, failedAt, earlier?.takeIf { it.at > window.start && it.at < failedAt })
        }

        private fun lane(lane: ScoreLane, window: TimeWindow, failedAt: Instant): Lane? =
            when (val values = lane.values) {
                is ScoreLane.Values.Replies -> line(values.samples, window)?.let { line ->
                    val end = values.lastReply?.let { line.runs.last().places.last() }
                    Lane(lane, Shape.Line(line.runs, end), 34)
                }

                is ScoreLane.Values.Failures -> steps(values.steps, window)?.let { Lane(lane, it, 40) }

                is ScoreLane.Values.Amounts -> line(values.samples, window)?.let { Lane(lane, Shape.Area(it.runs), 44) }

                is ScoreLane.Values.Counts -> bars(values, window, failedAt)?.let { Lane(lane, it, 30) }
            }

        private fun steps(all: List<FailureStep>, window: TimeWindow): Shape? {
            val steps = all.filter { it.count > 0 }.sortedBy { it.at }
            if (steps.isEmpty()) return null
            val total = steps.sumOf { it.count }
            var failed = 0
            val places = steps.flatMap { step ->
                val x = window.place(step.at)
                val before = Place(x, 1 - failed.toFloat() / total)
                failed += step.count
                listOf(before, Place(x, 1 - failed.toFloat() / total))
            }
            val start = listOf(Place(0f, 1f), Place(window.place(steps.first().at), 1f))
            return Shape.Steps(start + places + Place(1f, 0f))
        }

        private fun bars(values: ScoreLane.Values.Counts, window: TimeWindow, failedAt: Instant): Shape? {
            val steps = values.steps.filter { it.at + values.every > window.start && it.at < window.now }
            // Nothing counted is an answer too: the lane is empty then.
            if (steps.isEmpty()) return null
            val most = maxOf(FULL_HEIGHT, steps.maxOf { it.count })
            return Shape.Bars(
                steps.filter { it.count > 0 }.map {
                    val end = it.at + values.every
                    CountBar(window.place(it.at), window.place(end), it.count.toFloat() / most, end > failedAt)
                },
            )
        }

        /** From zero to a little above the highest value. */
        private fun line(all: List<Sample>, window: TimeWindow): MeasuredLine? {
            val samples = all.filter { it.at >= window.start && it.at <= window.now }.sortedBy { it.at }
            val values = samples.mapNotNull { it.known }
            val high = values.maxOrNull() ?: return null
            val range = minOf(0.0, values.min())..(if (high > 0) high * 1.15 else 1.0)
            return MeasuredLine.of(samples, window, range, null)
        }
    }
}
