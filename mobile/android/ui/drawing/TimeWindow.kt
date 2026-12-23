package com.serviceradar.mobile.ui.drawing

import java.time.Duration
import java.time.Instant
import java.time.ZoneId

/** The time that a drawing shows. It ends now, at the edge of the screen. Places on it are parts of the width. */
class TimeWindow(val start: Instant, now: Instant) {
    val now: Instant = maxOf(now, start.plusSeconds(1))

    fun place(at: Instant): Float = (seconds(start, at) / seconds(start, now)).coerceIn(0.0, 1.0).toFloat()

    /** The moment at a [place], which a finger can leave. */
    fun at(place: Float): Instant =
        start.plusMillis((seconds(start, now) * MILLIS * place.coerceIn(0f, 1f).toDouble()).toLong())

    /** Round times of the clock in the window, at most [limit] of them. */
    fun ticks(limit: Int, zone: ZoneId): List<Instant> =
        STEPS.firstNotNullOfOrNull { step -> ticks(step, zone).takeIf { it.size <= limit } }.orEmpty()

    private fun ticks(step: Duration, zone: ZoneId): List<Instant> {
        // As the clock is set now. Before a change to summer time the times are an hour off, but still full hours.
        val offset = zone.rules.getOffset(now).totalSeconds
        val length = step.seconds
        val first = Math.ceilDiv(start.plusNanos(999_999_999).epochSecond + offset, length) * length - offset
        return generateSequence(Instant.ofEpochSecond(first)) { it + step }.takeWhile { it < now }.toList()
    }

    companion object {
        private const val MILLIS = 1_000

        private val STEPS =
            listOf<Long>(1, 5, 10, 15, 30, 60, 120, 360, 720, 1440).map(Duration::ofMinutes)

        /** An outage with some time before it, so that the devices are seen answering first. */
        internal fun ofOutage(first: Instant, now: Instant): TimeWindow {
            val length = maxOf(Duration.ofMinutes(1), Duration.between(first, now))
            return TimeWindow(first - length.multipliedBy(35).dividedBy(100), first + length)
        }
    }
}

internal fun seconds(from: Instant, to: Instant): Double = Duration.between(from, to).toMillis() / 1000.0
