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
}
