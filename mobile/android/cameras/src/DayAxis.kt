package com.serviceradar.mobile.cameras

import java.time.Duration
import java.time.Instant

/**
 * A day of recordings that runs down, with its end or now on top. Each row is an hour.
 *
 * Beside the recorded time there is room for the words about a gap and for one picture an hour. Places are parts of an
 * hour from the top of the row.
 */
class DayAxis(day: Recordings.Day, recorded: RecordedDay, now: Instant) {
    data class Note(val gap: RecordingGap, val place: Double)

    /** [time] is that of its middle, and [block] has it. */
    data class Picture(val time: Instant, val block: String, val place: Double)

    /** Shorter than an hour at the end of today. */
    data class Row(
        val from: Instant,
        val to: Instant,
        val recorded: List<RecordedPart>,
        val gaps: List<RecordedPart>,
        val notes: List<Note>,
        val picture: Picture?,
    ) {
        /** In hours. */
        val length: Double
            get() = hours(from, to)

        fun placeOf(time: Instant): Double = hours(time, to)
    }

    val start: Instant = day.start
    val end: Instant = maxOf(minOf(now, day.end), start.plusSeconds(MINUTE))

    /** The newest first. */
    val rows: List<Row> = recorded.gaps(now).let { gaps ->
        generateSequence(start) { it.plusSeconds(HOUR) }.takeWhile { it < end }
            .map { row(it, minOf(it.plusSeconds(HOUR), end), recorded, gaps) }.toList().reversed()
    }

    /** [place] is in hours from the top. */
    fun timeAt(place: Double): Instant = maxOf(end.minusMillis((maxOf(0.0, place) * HOUR * MILLIS).toLong()), start)

    /** How far below the top a [time] is, in hours. */
    fun hoursTo(time: Instant): Double = hours(time, end)

    /** The row with this [time] in it. */
    fun indexOf(time: Instant): Int = rows.indexOfFirst { it.from <= time }.coerceAtLeast(0)

    companion object {
        /** How much of an hour the words about a gap take. */
        const val NOTE = 0.36

        /** How much of an hour a picture takes. */
        const val PICTURE = 0.64
        private const val ENOUGH = PICTURE - 0.001
        private const val HALF = 0.5
        private const val MINUTE = 60L
        private const val HOUR = 3_600L
        private const val MILLIS = 1_000.0

        private fun hours(from: Instant, to: Instant): Double = Duration.between(from, to).toMillis() / MILLIS / HOUR

        private fun row(from: Instant, to: Instant, recorded: RecordedDay, gaps: List<RecordingGap>): Row {
            fun inside(start: Instant, end: Instant) =
                RecordedPart(maxOf(start, from), minOf(end, to)).takeIf { it.from < it.to }
            val length = hours(from, to)
            val noted = gaps.reversed().mapNotNull { gap ->
                val middle = gap.from + Duration.between(gap.from, gap.to).dividedBy(2)
                (gap to hours(middle, to)).takeIf { middle >= from && middle < to && length >= NOTE }
            }
            // The words can also stand a little above or below the middle of their gap, when a picture has room then.
            val shifts = if (noted.size == 1) listOf(HALF, 0.0, 1.0) else listOf(HALF)
            val choices = shifts.map { notes(noted, it, length) }
            val notes = choices.find { room(it, length) != null } ?: choices.first()
            return Row(
                from,
                to,
                recorded.parts.mapNotNull { inside(it.from, it.to) },
                gaps.mapNotNull { inside(it.from, it.to) },
                notes,
                room(notes, length)?.let { picture(it, to, recorded) },
            )
        }

        /** [shift] is how much of the words stands above the middle of the gap. */
        private fun notes(gaps: List<Pair<RecordingGap, Double>>, shift: Double, length: Double): List<Note> {
            val notes = mutableListOf<Note>()
            for ((gap, middle) in gaps) {
                val place = (middle - shift * NOTE).coerceIn(0.0, length - NOTE)
                // A second gap close by has only its place on the line.
                if (notes.isEmpty() || place >= notes.last().place + NOTE) notes += Note(gap, place)
            }
            return notes
        }

        /** The largest room that the words leave. Null when a picture is larger. */
        private fun room(notes: List<Note>, length: Double): Pair<Double, Double>? {
            val starts = listOf(0.0) + notes.map { it.place + NOTE }
            val ends = notes.map { it.place } + length
            val largest = starts.zip(ends).maxBy { (start, end) -> end - start }
            return largest.takeIf { (start, end) -> end - start >= ENOUGH }
        }

        /** In the middle of the [room]. Null when nothing was recorded then. */
        private fun picture(room: Pair<Double, Double>, to: Instant, recorded: RecordedDay): Picture? {
            val middle = (room.first + room.second) / 2
            val time = to.minusMillis((middle * HOUR * MILLIS).toLong())
            return recorded.blockAt(time)?.let { Picture(time, it, middle - PICTURE / 2) }
        }
    }
}
