package com.serviceradar.mobile.ui

import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.LimitDrawing
import java.time.Instant
import kotlin.math.abs

private const val TOP = 14f
private const val HEIGHT = 150f

/**
 * A measurement over some time. A finger chooses the moment whose value the page shows, and TalkBack goes through the
 * time in steps. [at] is the chosen moment, and [sentence] its value.
 */
@Composable
fun MeasureChart(
    drawing: LimitDrawing,
    at: Instant?,
    sentence: String,
    value: (Double) -> String,
    time: (Instant) -> String,
    end: String,
    onChoose: (Instant) -> Unit,
    modifier: Modifier = Modifier,
) {
    val tone = LocalTone.current
    val color = LocalPalette.current.chart.first()
    val ground = LocalPalette.current.canvas
    val side = LocalPageSide.current
    val below = 26 * LocalDensity.current.fontScale
    val window = drawing.window
    val choose by rememberUpdatedState(onChoose)
    // The numbers stand beside the line, so that none of them lies on it.
    val numbers = numbersWidth(drawing.grid.map { value(it.value) })
    val touch = Modifier.pointerInput(window, numbers) {
        detectTapGestures { choose(window.at(partOf(it.x, side + numbers, side))) }
    }.pointerInput(window, numbers) {
        detectHorizontalDragGestures { change, _ ->
            choose(window.at(partOf(change.position.x, side + numbers, side)))
        }
    }
    val steps = Modifier.clearAndSetSemantics {
        contentDescription = sentence
        progressBarRangeInfo = ProgressBarRangeInfo(at?.let(window::place) ?: 1f, 0f..1f)
        setProgress {
            choose(window.at(it))
            true
        }
    }
    Sketch(modifier.fillMaxWidth().height((HEIGHT + below).dp).then(steps).then(touch)) {
        val left = (side + numbers).value
        val right = width - side.value
        val bottom = height - below
        val x = { place: Float -> left + place * (right - left) }
        val y = { place: Float -> TOP + place * (bottom - TOP) }
        for (run in drawing.line.runs) {
            val points = run.places.map { Offset(x(it.x), y(it.y)) }
            if (points.size == 1) {
                dot(points[0], 1.6f, color)
            } else {
                val ends = listOf(points.last().copy(y = bottom), points.first().copy(y = bottom))
                area(points + ends, color.copy(alpha = 0.28f))
                curve(points, color, 2f)
            }
        }
        for (line in drawing.grid) {
            line(left, y(line.place), right, y(line.place), if (line.place < 1f) tone.line else tone.outline, 1f)
            text(label(value(line.value), tone.muted), left - NUMBERS_APART, y(line.place), alignX = 1f)
        }
        val chosen = at ?: return@Sketch
        val place = x(window.place(chosen))
        line(place, 2f, place, bottom, tone.ink)
        drawing.line.runs.flatMap { it.places }.minByOrNull { abs(x(it.x) - place) }
            ?.takeIf { abs(x(it.x) - place) < 1.5f }?.let {
                dot(Offset(place, y(it.y)), 6f, ground)
                dot(Offset(place, y(it.y)), 4.5f, color)
            }
        times(time(window.start), time(chosen), end, left..right, place, bottom + 16, tone)
    }
}

private const val NUMBERS_APART = 6f

/** The room for the [numbers] at the start of a chart. */
@Composable
internal fun numbersWidth(numbers: List<String>): Dp {
    val measurer = rememberTextMeasurer()
    val widest = remember(numbers, LocalDensity.current) {
        numbers.maxOfOrNull { measurer.measure(it, TypeScale.caption, maxLines = 1).size.width } ?: 0
    }
    return with(LocalDensity.current) { widest.toDp() } + NUMBERS_APART.dp
}

/** Where a finger at [x] is between the [start] and the [end] of the line, from 0 to 1. */
private fun PointerInputScope.partOf(x: Float, start: Dp, end: Dp) =
    (x - start.toPx()) / (size.width - start.toPx() - end.toPx())
