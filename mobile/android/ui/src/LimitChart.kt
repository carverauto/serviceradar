package com.serviceradar.mobile.ui

import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.ui.drawing.LimitDrawing
import com.serviceradar.mobile.ui.drawing.MeasuredLine
import com.serviceradar.mobile.ui.drawing.Place
import java.time.Instant

private const val TOP = 12f

/** The measurement that raised an alert, with its limit. [end] is the time at its end, for something that is over. */
@Composable
fun LimitChart(
    drawing: LimitDrawing,
    value: (Double) -> String,
    time: (Instant) -> String,
    modifier: Modifier = Modifier,
    end: String = "now",
) {
    val tone = LocalTone.current
    val side = LocalPageSide.current.value
    val below = 26 * LocalDensity.current.fontScale
    Drawing(drawing.sentence(value, time, end), (164 + below).dp, modifier) {
        val labels = drawing.grid.map { label(value(it.value), tone.muted) }
        val right = width - side - labels.maxOf { it.width } - 10
        val bottom = height - below
        val y = { place: Float -> TOP + place * (bottom - TOP) }
        val point = { place: Place -> Offset(side + place.x * (right - side), y(place.y)) }
        for ((line, label) in drawing.grid.zip(labels)) {
            line(side, y(line.place), right, y(line.place), tone.line, 1f)
            text(label, width - side, y(line.place), alignX = 1f)
        }
        val limit = drawing.limitPlace?.let(y)
        for (run in drawing.line.runs) run(run, limit, tone, point)
        drawing.line.last?.let {
            dot(point(it), 4f, if (drawing.line.runs.last().isBeyond) tone.warning else tone.ink)
        }
        times(drawing, limit, tone, side..right, bottom, time, end)
        val words = drawing.limitText(value)
        if (limit != null && words != null) {
            line(side, limit, right, limit, tone.ink, dash = listOf(4f, 3f))
            // Above the line, or below it at the top of the drawing.
            val label = label(words, tone.ink, weight = FontWeight.Bold)
            if (limit < 24) text(label, side, limit + 4, alignY = 0f) else text(label, side, limit - 4, alignY = 1f)
        }
    }
}

/** The part beyond the limit is filled up to it. */
private fun Pen.run(run: MeasuredLine.Run, limit: Float?, tone: Tone, point: (Place) -> Offset) {
    val points = run.places.map(point)
    val color = if (run.isBeyond) tone.warning else tone.muted
    if (run.isBeyond && limit != null) {
        val ends = listOf(points.last().copy(y = limit), points.first().copy(y = limit))
        area(points + ends, tone.warning.copy(alpha = 0.25f))
    }
    if (points.size == 1) dot(points[0], 1.5f, color) else curve(points, color, if (run.isBeyond) 2.5f else 1.8f)
}

private fun Pen.times(
    drawing: LimitDrawing,
    limit: Float?,
    tone: Tone,
    range: ClosedFloatingPointRange<Float>,
    bottom: Float,
    time: (Instant) -> String,
    now: String,
) {
    val y = bottom + 16
    val start = label(time(drawing.window.start), tone.muted)
    val last = label(now, tone.muted)
    text(start, range.start, y)
    text(last, range.endInclusive, y, alignX = 1f)
    val since = drawing.beyondSince ?: return
    val place = range.start + drawing.window.place(since) * (range.endInclusive - range.start)
    val words = label(time(since), tone.ink, weight = FontWeight.Bold)
    val end = range.endInclusive - last.width - 8
    val from = maxOf(range.start + start.width + 8, minOf(place - words.width / 2, end - words.width))
    if (from + words.width > end + 1 || limit == null) return
    line(place, limit, place, bottom + 4, tone.outline)
    text(words, from, y)
}
