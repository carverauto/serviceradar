package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.LimitDrawing
import java.time.Instant

private const val TOP = 12f

/**
 * The replies of a device that went offline. After the [last] one the ground is red, up to the [end] of the time. No
 * value stands there, because there is none. [title] is what the drawing says.
 */
@Composable
fun ReplyChart(
    drawing: LimitDrawing,
    last: Instant,
    title: String,
    value: (Double) -> String,
    time: (Instant) -> String,
    end: String,
    modifier: Modifier = Modifier,
) {
    val tone = LocalTone.current
    val side = LocalPageSide.current.value
    val below = 26 * LocalDensity.current.fontScale
    val numbers = numbersWidth(drawing.grid.map { value(it.value) }).value
    Drawing(title, (128 + below).dp, modifier) {
        val bottom = height - below
        val right = width - side
        val left = side + numbers
        val x = { place: Float -> left + place * (right - left) }
        val y = { place: Float -> TOP + place * (bottom - TOP) }
        val stop = x(drawing.window.place(last))
        for (line in drawing.grid) {
            line(left, y(line.place), stop, y(line.place), tone.line, 1f)
            text(label(value(line.value), tone.muted), left - 6, y(line.place), alignX = 1f)
        }
        // To the edge of the page: it goes on.
        bar(stop, TOP, width - stop, bottom - TOP, tone.critical.copy(alpha = 0.12f))
        for (run in drawing.line.runs) {
            val points = run.places.map { Offset(x(it.x), y(it.y)) }
            if (points.size == 1) dot(points[0], 1.6f, tone.ink) else curve(points, tone.ink, 2f)
        }
        line(left, bottom, width, bottom, tone.outline, 1f)
        line(stop, TOP, stop, bottom + 4, tone.ink)
        drawing.line.runs.lastOrNull()?.places?.last()?.let { cross(Offset(x(it.x), y(it.y)), tone.critical) }
        val words = label("No reply", tone.criticalText, TypeScale.label, FontWeight.SemiBold)
        if (right - stop > words.width + 12) text(words, (stop + right) / 2, (TOP + bottom) / 2, alignX = 0.5f)
        times(time(drawing.window.start), time(last), end, left..right, stop, bottom + 16, tone)
    }
}

private fun Pen.cross(center: Offset, color: Color) {
    for (y in listOf(4.5f, -4.5f)) {
        line(center.x - 4.5f, center.y - y, center.x + 4.5f, center.y + y, color, 2.5f)
    }
}

/** The time of [stop] matters most. Another one gives way to it. */
internal fun Pen.times(
    start: String,
    stop: String,
    end: String,
    range: ClosedFloatingPointRange<Float>,
    place: Float,
    y: Float,
    tone: Tone,
) {
    val middle = label(stop, tone.ink, weight = FontWeight.Bold)
    val from = (place - middle.width / 2).coerceIn(range.start, range.endInclusive - middle.width)
    text(middle, from, y)
    val first = label(start, tone.muted)
    if (range.start + first.width + 8 < from) text(first, range.start, y)
    val last = label(end, tone.muted)
    if (range.endInclusive - last.width - 8 > from + middle.width) text(last, range.endInclusive, y, alignX = 1f)
}
