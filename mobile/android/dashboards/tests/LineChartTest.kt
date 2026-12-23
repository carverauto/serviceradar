package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.LineChart
import com.serviceradar.mobile.dashboards.view.PanelView
import io.kotest.property.Arb
import io.kotest.property.arbitrary.bind
import io.kotest.property.arbitrary.boolean
import io.kotest.property.arbitrary.choice
import io.kotest.property.arbitrary.double
import io.kotest.property.arbitrary.filter
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.long
import io.kotest.property.arbitrary.orNull
import io.kotest.property.checkAll
import java.time.Instant
import java.time.ZoneOffset
import java.util.Locale
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LineChartTest {
    private val formats = Formats(ZoneOffset.UTC, Locale.GERMANY)
    private val start = Instant.parse("2026-05-04T10:00:00Z")

    private fun line(name: String, vararg values: Double?) = PanelData.Series.Line(
        name,
        values.mapIndexed { minute, value ->
            Point(start.plusSeconds(minute * 60L), value)
        },
    )

    private fun chart(lines: List<PanelData.Series.Line>, isArea: Boolean = false, unit: String? = null): LineChart? {
        val style = if (isArea) PanelData.Series.Style.AREA else PanelData.Series.Style.LINE
        val result = PanelResult("panel-1", start, PanelData.Series(style, unit, lines, truncated = false), null)
        val body = PanelView.of(PanelState(result), formats) { "" }.body
        return (body as? PanelView.Body.Chart)?.chart
    }

    private fun shown(vararg values: Double?, isArea: Boolean = false): LineChart =
        checkNotNull(chart(listOf(line("in", *values)), isArea))

    // The decoder lets only finite numbers through.
    private val anyValue =
        Arb.choice(Arb.double(-1e6, 1e6), Arb.double(0.0, 1e-6), Arb.double()).filter { it.isFinite() }
    private val anyPoints =
        Arb.list(Arb.bind(Arb.long(0L..10_000_000L), anyValue.orNull(0.2)) { at, value -> at to value }, 0..30)

    /** Whatever a query returns, it is drawn within the chart. */
    @Test
    fun everyValueIsOnTheChart() {
        runBlocking {
            checkAll(2_000, Arb.list(anyPoints, 0..4), Arb.boolean()) { all, isArea ->
                val lines = all.map { points ->
                    PanelData.Series.Line("", points.map { (at, value) -> Point(start.plusSeconds(at), value) })
                }
                val values = lines.flatMap { line -> line.points.mapNotNull { it.value } }
                val chart = chart(lines, isArea)
                assertEquals(values.isEmpty(), chart == null)
                if (chart == null) return@checkAll
                val spots = chart.lines.flatMap { it.parts.flatten() }
                assertEquals(values.size, spots.size)
                assertTrue("$spots", spots.all { it.x in 0f..1f && it.y in 0f..1f })
                // A larger value is never drawn lower.
                val byValue = values.zip(spots.map { it.y }).sortedBy { it.first }
                assertTrue(byValue.zipWithNext().all { (low, high) -> low.second <= high.second })
                val ticks = chart.ticks.map { it.y }
                assertEquals(listOf(0f, 1f), listOf(ticks.first(), ticks.last()))
                assertEquals(ticks.sorted().distinct(), ticks)
                assertTrue("$ticks", ticks.size in 2..5)
            }
        }
    }

    @Test
    fun theAxisHasRoundNumbers() {
        fun ticks(vararg values: Double, isArea: Boolean = false) =
            shown(*values.toTypedArray(), isArea = isArea).ticks.map { it.text }
        assertEquals(listOf("90", "92", "94", "96", "98"), ticks(91.0, 97.0))
        // A filled area shows how much there is, so it starts at zero.
        assertEquals(listOf("0", "50", "100"), ticks(91.0, 97.0, isArea = true))
        assertEquals(listOf("0", "20", "40", "60"), ticks(42.0, 42.0))
        assertEquals(listOf("0", "0.5", "1"), ticks(0.0))
        assertEquals(listOf("0", "10M", "20M", "30M"), ticks(0.0, 25e6))
        assertEquals(listOf("-10", "0", "10", "20"), ticks(-7.0, 18.0))
    }

    @Test
    fun aGapInterruptsTheLine() {
        val parts = shown(1.0, 2.0, null, null, 3.0, null, 1.0, 2.0).lines.single().parts
        assertEquals(listOf(2, 1, 2), parts.map { it.size })
        assertEquals(listOf(0f, 1f), listOf(parts.first().first().x, parts.last().last().x))
        assertNull("there is nothing to draw", chart(listOf(line("in", null, null))))
    }

    @Test
    fun aValueThatIsNoNumberIsAGap() {
        val chart = shown(1.0, Double.NaN, 3.0, Double.POSITIVE_INFINITY)
        assertEquals(listOf(1, 1), chart.lines.single().parts.map { it.size })
        assertEquals("in: latest 3, lowest 1, highest 3.", chart.description.substringAfter(". "))
    }

    @Test
    fun timesFarApartOrCloseTogetherHaveTheirPlace() {
        fun xs(vararg times: Instant) =
            checkNotNull(chart(listOf(PanelData.Series.Line("", times.map { Point(it, 1.0) }))))
                .lines.single().parts.single().map { it.x }
        // Their span in milliseconds is too large for a Long.
        val first = Instant.parse("-200000000-01-01T00:00:00Z")
        val last = Instant.parse("+200000000-01-01T00:00:00Z")
        assertEquals(listOf(0f, 1f), xs(first, last))
        assertEquals(listOf(0f, 0.5f, 1f), xs(start, start.plusNanos(500_000), start.plusNanos(1_000_000)))
    }

    @Test
    fun coloursAreNeverUsedTwice() {
        val lines = checkNotNull(chart(List(8) { line("line $it", 1.0) })).lines
        assertEquals(listOf(0, 1, 2, 3, 4, 5, null, null), lines.map { it.color })
    }

    @Test
    fun aScreenReaderSaysWhatTheChartShows() {
        val lines = listOf(line("in", 64.0, 81.25, null), line("out", null, null, null))
        val chart = checkNotNull(chart(lines, unit = "Mbps"))
        assertEquals(
            "Line chart from 10:00 to 10:02. in: latest 81.25 Mbps, lowest 64 Mbps, highest 81.25 Mbps. out: No data.",
            chart.description,
        )
        assertEquals(listOf("81.25 Mbps", "No data"), chart.lines.map { it.latest })
        val days = listOf(PanelData.Series.Line("", listOf(Point(start, 1.0), Point(start.plusSeconds(200_000), 2.0))))
        val overDays = checkNotNull(chart(days))
        assertEquals("04.05.2026" to "06.05.2026", overDays.start to overDays.end)
    }
}
