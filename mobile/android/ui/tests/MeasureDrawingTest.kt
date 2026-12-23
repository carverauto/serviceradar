package com.serviceradar.mobile.ui.drawing

import java.time.Duration
import java.time.ZoneId
import org.junit.Assert.assertEquals
import org.junit.Test

class MeasureDrawingTest {
    @Test
    fun `a measurement with its limit`() {
        for (expected in cases["limits"].list) {
            val side = if (expected["side"].text == "above") Limit.Side.ABOVE else Limit.Side.BELOW
            val limit = expected["limit"].optional?.let { Limit(it.number, side) }
            val drawing = LimitDrawing.of(expected["samples"].samples, limit, expected["now"].time)!!
            assertClose(expected["grid"].numbers, drawing.grid.map { it.value.toFloat() })
            assertEquals(expected["limit_place"].optional?.number?.toFloat(), drawing.limitPlace)
            val runs = expected["runs"].list
            assertEquals(runs.map { it["is_beyond"].flag }, drawing.line.runs.map { it.isBeyond })
            for ((run, wanted) in drawing.line.runs.zip(runs)) assertClose(wanted["places"].numbers, run.places.numbers)
            assertClose(expected["last"].optional?.numbers.orEmpty(), listOfNotNull(drawing.line.last).numbers)
            assertEquals(expected["sentence"].text, drawing.sentence({ "%.0f".format(it) }, ::clock))
        }
    }

    @Test
    fun `nobody knows since when it is above a limit that it was above at first`() {
        val now = cases["ticks"][0]["now"].time
        val samples = listOf(95.0, 91.0, 92.0).mapIndexed { index, value ->
            Sample(now.plusSeconds(index * 60L), value)
        }
        fun sentence(limit: Double): String {
            val drawing = LimitDrawing.of(samples, Limit(limit, Limit.Side.ABOVE), now.plusSeconds(120))!!
            return drawing.sentence({ "%.0f".format(it) }, { "minute ${Duration.between(now, it).toMinutes()}" })
        }
        assertEquals("Now 92, above the limit of 90 since minute 0 or longer.", sentence(90.0))
        assertEquals("Now 92, above the limit of 91 since minute 2.", sentence(91.0))
    }

    @Test
    fun `a single error is a small bar`() {
        val now = cases["ticks"][0]["now"].time
        fun heights(vararg counts: Int): List<Float> {
            val steps = counts.mapIndexed { index, count -> FailureStep(now.minusSeconds(60L * (index + 1)), count) }
            val lane = ScoreLane("Errors", "", ScoreLane.Values.Counts(steps, Duration.ofMinutes(1)))
            val score = TimeScore.of(listOf(lane), now.minusSeconds(600), now, now)!!
            return (score.lanes.single().shape as TimeScore.Shape.Bars).bars.map { it.height }
        }
        assertEquals(listOf(0.2f), heights(1))
        assertEquals(listOf(0.1f, 1f), heights(1, 10))
    }

    @Test
    fun `a steady small line is in the middle`() {
        val now = cases["ticks"][0]["now"].time
        val line = MeasuredLine.small(listOf(Sample(now.minusSeconds(60), 5.0), Sample(now, 5.0)), null)
        assertEquals(listOf(Place(0f, 0.5f), Place(1f, 0.5f)), line.runs.single().places)
    }

    @Test
    fun `the measures of an alert on one axis`() {
        val expected = cases["score"]
        val replies = expected["replies"]
        val failures = expected["failures"]
        val counts = expected["counts"]
        val replyValues = ScoreLane.Values.Replies(replies["samples"].samples, replies["last_reply"].time)
        val countValues =
            ScoreLane.Values.Counts(counts["steps"].steps, Duration.ofMinutes(counts["every"].int.toLong()))
        val lanes = listOf(
            ScoreLane("Reply time", "none", replyValues, isFault = true, before = "2 ms"),
            ScoreLane("Offline", "4 of 31", ScoreLane.Values.Failures(failures["steps"].steps)),
            ScoreLane("Traffic", "none", ScoreLane.Values.Amounts(emptyList())),
            ScoreLane("Drops", "15", countValues),
        )
        val score = TimeScore.of(
            lanes,
            expected["start"].time,
            expected["failed_at"].time,
            expected["now"].time,
            TimeScore.Earlier(expected["earlier"].time, "power lost"),
        )!!
        assertEquals(listOf("Reply time", "Offline", "Drops"), score.lanes.map { it.lane.name })
        val line = score.lanes[0].shape as TimeScore.Shape.Line
        assertClose(replies["runs"].numbers, line.runs.flatMap { it.places.numbers })
        assertClose(replies["end"].numbers, listOfNotNull(line.end).numbers)
        assertClose(failures["places"].numbers, (score.lanes[1].shape as TimeScore.Shape.Steps).places.numbers)
        val bars = (score.lanes[2].shape as TimeScore.Shape.Bars).bars
        val wanted = counts["bars"].list
        assertClose(
            wanted.flatMap {
                it.list.take(3).flatMap { part -> part.numbers }
            },
            bars.flatMap { listOf(it.start, it.end, it.height) },
        )
        assertEquals(wanted.map { it[3].flag }, bars.map { it.isAfterFailure })
        assertEquals(expected["sentence"].text, score.sentence(::clock))
    }

    @Test
    fun `round times on an axis`() {
        for (expected in cases["ticks"].list) {
            val window = TimeWindow(expected["start"].time, expected["now"].time)
            val ticks = window.ticks(expected["limit"].int, ZoneId.of(expected["zone"].text))
            assertEquals(expected["ticks"].list.map { it.time }, ticks)
        }
    }

    @Test
    fun `lengths of time and long names in words`() {
        for (case in cases["durations"].list) {
            assertEquals(case[1].text, durationText(Duration.ofSeconds(case[0].int.toLong())))
        }
        for (case in cases["short_names"].list) assertEquals(case[2].text, shortened(case[0].text, case[1].int))
    }

    @Test
    fun `a line ends between words, and only a name longer than it loses its middle`() {
        fun lines(text: String, width: Int) = unbroken(text) { it.length <= width }.split("\u2060")
        assertEquals(listOf("CPU is high on core-", "sw-", "01"), lines("CPU is high on core-sw-01", 12))
        assertEquals(listOf("Offline at core…g-", "01"), lines("Offline at core-sw-building-01", 9))
        // Its words have no space between them, so a line has to end somewhere.
        assertEquals(listOf("\u6771\u4eac\u99c5-01"), lines("\u6771\u4eac\u99c5-01", 4))
    }

    @Test
    fun `no line ends between a number and its unit`() {
        fun parts(text: String) = text.withWholeUnits.split(' ')
        assertEquals(listOf("Last", "active", "1\u00A0day", "9\u00A0h", "ago"), parts("Last active 1 day 9 h ago"))
        assertEquals(listOf("4.5\u00A0Mbit/s", "of", "2\u00A0Gbit/s"), parts("4.5 Mbit/s of 2 Gbit/s"))
        assertEquals(listOf("7:32\u00A0PM,", "16", "Dec"), parts("7:32 PM, 16 Dec"))
        // Other words after a number are no units.
        assertEquals(listOf("2", "devices", "and", "1", "hub"), parts("2 devices and 1 hub"))
    }
}
