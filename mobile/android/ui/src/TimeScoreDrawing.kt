package com.serviceradar.mobile.ui

import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Palette
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.Place
import com.serviceradar.mobile.ui.drawing.ScoreLane
import com.serviceradar.mobile.ui.drawing.TimeScore
import java.time.Instant
import java.time.ZoneId

/**
 * What happened around an alert: its measures below each other on one axis of time. The names stand above their lanes,
 * so that no line crosses a word. [end] is the time at the edge, for something that is over.
 */
@Composable
fun TimeScoreDrawing(
    score: TimeScore,
    time: (Instant) -> String,
    modifier: Modifier = Modifier,
    zone: ZoneId = ZoneId.systemDefault(),
    end: String = "now",
) {
    val palette = LocalPalette.current
    val tone = LocalTone.current
    val side = LocalPageSide.current.value
    val head = 25 * LocalDensity.current.fontScale
    val lanesHeight = score.lanes.fold(0f) { sum, lane -> sum + head + lane.height + 7 }
    Drawing(score.sentence(time), (head + lanesHeight + head).dp, modifier) {
        ScorePen(this, score, palette, tone, side, head, time, end).draw(lanesHeight, zone)
    }
}

private class ScorePen(
    private val pen: Pen,
    private val score: TimeScore,
    private val palette: Palette,
    private val tone: Tone,
    private val side: Float,
    private val head: Float,
    private val time: (Instant) -> String,
    private val end: String,
) {
    private val right = pen.width - side
    private val failed = x(score.window.place(score.failedAt))

    private fun x(place: Float) = side + place * (pen.width - side)

    fun draw(lanesHeight: Float, zone: ZoneId) {
        val wash = palette.status(Status.CRITICAL).background
        pen.bar(failed, head - 4, pen.width - failed, lanesHeight, wash)
        val earlier = score.earlier?.let { x(score.window.place(it.at)) }
        top(earlier)
        var y = head
        for (lane in score.lanes) {
            head(lane.lane, y + head / 2)
            val plot = Rect(side, y + head, pen.width, y + head + lane.height)
            shape(lane.shape, plot)
            earlier?.let { pen.line(it, plot.top - 2, it, plot.bottom, tone.warning, dash = listOf(3f, 3f)) }
            pen.line(failed, plot.top - 2, failed, plot.bottom, tone.ink)
            y = plot.bottom + 7
        }
        val axis = y - 5
        pen.line(side, axis, pen.width, axis, tone.outline, 1f)
        var free = side
        for (tick in score.window.ticks(4, zone)) {
            val label = pen.label(time(tick), tone.muted)
            val place = x(score.window.place(tick))
            if (place < free || place + label.width > right) continue
            pen.text(label, place, axis + 12)
            free = place + label.width + 12
        }
    }

    private fun top(earlier: Float?) {
        val y = head * 0.36f
        val title = pen.label(time(score.failedAt), tone.ink, TypeScale.detail, FontWeight.Bold)
        val now = pen.label(end, tone.muted)
        val half = title.width / 2
        val middle = minOf(maxOf(failed, side + half), right - now.width - 8 - half)
        pen.text(title, middle, y, alignX = 0.5f)
        pen.text(now, right, y, alignX = 1f)
        val what = score.earlier
        if (earlier == null || what == null) return
        val free = middle - half - 10
        val color = palette.status(Status.WARNING).foreground
        listOf("${time(what.at)} ${what.what}", time(what.at))
            .map { pen.label(it, color, TypeScale.label, FontWeight.SemiBold) }
            .firstOrNull { side + it.width <= free }
            ?.let { pen.text(it, maxOf(side, minOf(earlier, free - it.width)), y) }
    }

    private fun head(lane: ScoreLane, y: Float) {
        val color = if (lane.isFault) tone.criticalText else tone.ink
        val value = pen.label(lane.value, color, TypeScale.detail, FontWeight.Bold)
        val free = right - value.width - 12
        val name = pen.fitted(lane.name, free - side, tone.ink, TypeScale.label, FontWeight.SemiBold)
        pen.text(name, side, y)
        pen.text(value, right, y, alignX = 1f)
        val before = lane.before?.let { pen.label("$it before", tone.muted) } ?: return
        val end = minOf(failed - 8, free)
        if (end - before.width > side + name.width + 8) pen.text(before, end, y, alignX = 1f)
    }

    private fun shape(shape: TimeScore.Shape, plot: Rect) {
        val point = { place: Place ->
            Offset(plot.left + place.x * plot.width, plot.top + 2 + place.y * (plot.height - 4))
        }
        when (shape) {
            is TimeScore.Shape.Line -> {
                for (run in shape.runs) pen.curve(run.places.map(point), tone.ink, 1.8f)
                shape.end?.let { noReply(point(it)) }
            }

            is TimeScore.Shape.Steps -> {
                val points = shape.places.map(point)
                val (start, first) = points
                pen.line(start.x, start.y, first.x, first.y, tone.outline, 2f)
                under(points.drop(1), plot, tone.critical, 0.3f)
                pen.curve(points.drop(1), tone.critical, 2f, StrokeJoin.Miter)
            }

            is TimeScore.Shape.Area -> for (run in shape.runs) {
                under(run.places.map(point), plot, palette.chart[0], 0.22f)
                pen.curve(run.places.map(point), palette.chart[0], 2f)
            }

            is TimeScore.Shape.Bars -> for (bar in shape.bars) {
                val start = plot.left + bar.start * plot.width
                val width = maxOf(1f, (bar.end - bar.start) * plot.width - 1.8f)
                val height = maxOf(1.5f, bar.height * plot.height)
                val color = if (bar.isAfterFailure) tone.critical else tone.muted
                pen.bar(start + 0.8f, plot.bottom - height, width, height, color, 1f)
            }
        }
    }

    private fun under(points: List<Offset>, plot: Rect, color: Color, alpha: Float) {
        val ends = listOf(points.last().copy(y = plot.bottom), points.first().copy(y = plot.bottom))
        pen.area(points + ends, color.copy(alpha = alpha))
    }

    /** A cross at the last reply. The value of the lane has the words. */
    private fun noReply(last: Offset) {
        for (side in listOf(4.2f, -4.2f)) {
            pen.line(last.x - 4.2f, last.y - side, last.x + 4.2f, last.y + side, tone.critical, 2.4f)
        }
    }
}
