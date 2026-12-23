package com.serviceradar.mobile.cameras

import java.time.Duration
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DayAxisTest {
    private val june = Recordings.Day(LocalDate.parse("2026-06-12"), ZoneOffset.UTC)

    private fun at(time: String): Instant = Instant.parse("2026-06-12T$time:00Z")

    private fun axis(vararg parts: Pair<String, String>, day: Recordings.Day = june, now: Instant = day.end): DayAxis {
        val blocks = parts.map { (from, to) ->
            """{"id":"at-$from","timeline_start_us":${microsOf(at(from))},"playable?":true,
                "timeline_end_us":${microsOf(at(to))},"stream_profile_id":"main"}"""
        }
        val recorded = RecordedDay.decode("""{"data":{"blocks":$blocks}}""".toByteArray(), day.start, day.end)
        return DayAxis(day, recorded, now)
    }

    private fun DayAxis.hour(name: String): DayAxis.Row = rows.single { it.from == at(name) }

    @Test
    fun theNewestHourIsOnTopAndEndsNow() {
        val axis = axis("00:00" to "11:00", now = at("11:45"))
        assertEquals(listOf(at("11:00"), at("10:00"), at("09:00")), axis.rows.take(3).map { it.from })
        assertEquals(0.75, axis.rows.first().length, 0.0)
        assertEquals(12, axis.rows.size)
        assertEquals(at("10:15"), axis.timeAt(1.5))
        assertEquals("above the top", at("11:45"), axis.timeAt(-1.0))
        assertEquals("below the end", june.start, axis.timeAt(99.0))
        assertEquals(1, axis.indexOf(at("10:15")))
    }

    @Test
    fun aDayWithAClockChangeHasAllOfItsHours() {
        val long = Recordings.Day(LocalDate.parse("2026-11-01"), ZoneId.of("America/Chicago"))
        assertEquals(25, axis(day = long).rows.size)
    }

    /** The words about a gap stand beside its middle, and a picture has the rest of the hour. */
    @Test
    fun wordsAndPicturesDoNotMeet() {
        val axis = axis("00:00" to "08:10", "08:20" to "09:24", "09:36" to "12:00", now = at("12:00"))
        for (row in axis.rows) {
            val taken = row.notes.map { it.place to it.place + DayAxis.NOTE } +
                listOfNotNull(row.picture?.let { it.place to it.place + DayAxis.PICTURE })
            val inOrder = taken.sortedBy { it.first }
            assertTrue("$row", inOrder.zipWithNext().all { (a, b) -> a.second <= b.first + 0.001 })
            assertTrue("$row", inOrder.all { (from, to) -> from >= 0 && to <= row.length + 0.001 })
        }
        assertEquals("10 min", axis.hour("08:00").notes.single().gap.length)
        assertEquals("12 min", axis.hour("09:00").notes.single().gap.length)
        assertEquals(at("10:30"), axis.hour("10:00").picture?.time)
    }

    @Test
    fun aPictureIsOfARecordedTime() {
        val axis = axis("02:00" to "02:10", "05:00" to "06:00")
        assertNull("nothing was recorded", axis.hour("03:00").picture)
        assertEquals("at-05:00", axis.hour("05:00").picture?.block)
        val gap = axis.rows.flatMap { it.notes }.single().gap
        assertEquals(Duration.ofMinutes(170), Duration.between(gap.from, gap.to))
    }
}
