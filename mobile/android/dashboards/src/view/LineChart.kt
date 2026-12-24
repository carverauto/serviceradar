package com.serviceradar.mobile.dashboards.view

import com.serviceradar.mobile.dashboards.PanelData
import com.serviceradar.mobile.dashboards.Point
import java.time.Instant

/** A place in a chart: [x] from 0 at the left to 1 at the right, [y] from 0 at the bottom to 1 at the top. */
data class Spot(val x: Float, val y: Float)

/** Lines over time, ready to be drawn. */
data class LineChart(
    val isArea: Boolean,
    val unit: String?,
    val lines: List<Line>,
    val ticks: List<Tick>,
    /** Where a filled area starts, from 0 at the bottom to 1 at the top. */
    val zero: Float,
    val start: String,
    val end: String,
    /** What a screen reader says. */
    val description: String,
) {
    /** The parts of a line between its gaps. A part can be a single spot. */
    data class Line(val name: String, val color: Int?, val parts: List<List<Spot>>, val latest: String)

    data class Tick(val y: Float, val text: String)

    companion object {
        /** So many lines have a colour of their own. The others share a quiet one, because colours never repeat. */
        const val COLORS = 6

        /** Returns null when there is no value to draw. */
        fun of(data: PanelData.Series, formats: Formats): LineChart? {
            val isArea = data.style == PanelData.Series.Style.AREA
            return of(data.series, isArea, data.unit, if (isArea) "Area chart" else "Line chart", formats)
        }

        internal fun trend(points: List<Point>, unit: String?, formats: Formats): LineChart? =
            of(listOf(PanelData.Series.Line("", points)), isArea = false, unit, "Trend", formats)

        private fun of(
            drawn: List<PanelData.Series.Line>,
            isArea: Boolean,
            unit: String?,
            kind: String,
            formats: Formats,
        ): LineChart? {
            // A value that is no finite number has no place on the axis, so it is a gap.
            val series = drawn.map { line ->
                line.copy(points = line.points.map { if (it.value?.isFinite() == false) it.copy(value = null) else it })
            }
            val values = series.flatMap { line -> line.points.mapNotNull { it.value } }
            if (values.isEmpty()) return null
            val times = series.flatMap { line -> line.points.map { it.time } }
            val (start, end) = times.min() to times.max()
            val axis = ValueAxis.of(values, fromZero = isArea)
            val lines =
                series.mapIndexed { index, line ->
                    val latest = line.points.lastOrNull { it.value != null }?.value
                    Line(
                        line.name,
                        index.takeIf { it < COLORS },
                        parts(line.points) {
                            Spot(position(it.time, start, end), axis.position(checkNotNull(it.value)))
                        },
                        latest?.let { withUnit(numberText(it), unit) } ?: NO_DATA,
                    )
                }
            val (startText, endText) = formats.ends(start, end)
            return LineChart(
                isArea,
                unit,
                lines,
                axis.ticks.map { Tick(axis.position(it), numberText(it)) },
                axis.position(0.0),
                startText,
                endText,
                (listOf("$kind from $startText to $endText.") + series.map { describe(it, unit) }).joinToString(" "),
            )
        }

        private fun parts(points: List<Point>, spot: (Point) -> Spot): List<List<Spot>> {
            val parts = mutableListOf(mutableListOf<Spot>())
            for (point in points) {
                if (point.value != null) parts.last() += spot(point) else parts += mutableListOf<Spot>()
            }
            return parts.filter { it.isNotEmpty() }
        }

        /** A chart of one moment has it in the middle. */
        private fun position(time: Instant, start: Instant, end: Instant): Float {
            val whole = seconds(start, end)
            return if (whole == 0.0) 0.5f else (seconds(start, time) / whole).toFloat()
        }

        /** Seconds from [from] to [to]. A Double holds the span of any two times, unlike milliseconds in a Long. */
        private fun seconds(from: Instant, to: Instant): Double =
            (to.epochSecond - from.epochSecond).toDouble() + (to.nano - from.nano) / 1e9

        private fun describe(line: PanelData.Series.Line, unit: String?): String {
            val name = if (line.name.isEmpty()) "" else "${line.name}: "
            val values = line.points.mapNotNull { it.value }
            if (values.isEmpty()) return "$name$NO_DATA."
            val (latest, lowest, highest) =
                listOf(values.last(), values.min(), values.max()).map { withUnit(numberText(it), unit) }
            return "${name}latest $latest, lowest $lowest, highest $highest."
        }
    }
}
