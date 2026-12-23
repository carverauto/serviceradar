package com.serviceradar.mobile.video

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.cameras.RecordedDay
import com.serviceradar.mobile.cameras.Recordings
import com.serviceradar.mobile.design.Palette
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Duration
import java.time.Instant

private val HEIGHT = 56.dp
private val LINE = 2.dp

/**
 * A whole day from left to right. What was recorded is a high bar, and a gap only a thin line. The time [at] is
 * marked. A finger goes to a time when it leaves the timeline, and says before with [onScrub] where it is.
 */
@Composable
internal fun Timeline(
    day: Recordings.Day,
    recorded: RecordedDay,
    at: Instant?,
    onScrub: (Instant?) -> Unit,
    onJump: (Instant) -> Unit,
) = Column(verticalArrangement = Arrangement.spacedBy(Spacing.xsmall)) {
    val palette = LocalPalette.current
    val scrub by rememberUpdatedState(onScrub)
    val jump by rememberUpdatedState(onJump)
    val label = stringResource(R.string.timeline)
    val time = at?.let { rememberTimes(day.zone).second(it) }
    Canvas(
        Modifier
            .fillMaxWidth()
            .height(HEIGHT)
            // At its ends a finger would otherwise go back to the screen before.
            .systemGestureExclusion()
            .pointerInput(day) { detectTapGestures { jump(day.timeAt(it.x / size.width)) } }
            .pointerInput(day) { detectScrubbing(day, { scrub(it) }, { jump(it) }) }
            .clearAndSetSemantics {
                contentDescription = label
                time?.let { stateDescription = it }
                progressBarRangeInfo = ProgressBarRangeInfo(at?.let(day::partOf) ?: 0f, 0f..1f)
                setProgress {
                    jump(day.timeAt(it))
                    true
                }
            },
    ) {
        drawRecorded(day, recorded, palette)
        at?.let { drawMark(day.partOf(it) * size.width, palette) }
    }
    val formats = rememberFormats()
    Row(Modifier.fillMaxWidth()) {
        // With the same room for each, large text wraps in all of them.
        for ((part, align) in listOf(0f to TextAlign.Start, 0.5f to TextAlign.Center, 1f to TextAlign.End)) {
            Text(
                formats.time(day.timeAt(part)),
                Modifier.weight(1f),
                color = palette.muted,
                textAlign = align,
                style = MaterialTheme.typography.bodySmall,
            )
        }
    }
}

private suspend fun PointerInputScope.detectScrubbing(
    day: Recordings.Day,
    onScrub: (Instant?) -> Unit,
    onJump: (Instant) -> Unit,
) {
    var time = day.start

    fun move(x: Float) {
        time = day.timeAt(x / size.width)
        onScrub(time)
    }

    detectHorizontalDragGestures(
        onDragStart = { move(it.x) },
        onDragEnd = {
            onScrub(null)
            onJump(time)
        },
        onDragCancel = { onScrub(null) },
    ) { change, _ -> move(change.position.x) }
}

private fun DrawScope.drawRecorded(day: Recordings.Day, recorded: RecordedDay, palette: Palette) {
    val middle = size.height / 2
    drawLine(palette.outline, Offset(0f, middle), Offset(size.width, middle), LINE.toPx())
    val (top, height) = size.height / 4 to size.height / 2
    for (part in recorded.parts) {
        val left = day.partOf(part.from) * size.width
        // A short one can still be seen.
        val width = maxOf(day.partOf(part.to) * size.width - left, 1.dp.toPx())
        drawRect(palette.brand, Offset(left, top), Size(width, height))
    }
}

private fun DrawScope.drawMark(x: Float, palette: Palette) {
    val width = LINE.toPx() * 2
    val edge = LINE.toPx()
    val left = (x - width / 2).coerceIn(0f, size.width - width)
    val corner = CornerRadius(Radius.small.toPx())
    // The edge keeps it apart from the bars.
    val (outer, inner) = Size(width + 2 * edge, size.height) to Size(width, size.height)
    drawRoundRect(palette.surface, Offset(left - edge, 0f), outer, corner)
    drawRoundRect(palette.ink, Offset(left, 0f), inner, corner)
}

/** How much of the day is over at [time], from 0 to 1. */
private fun Recordings.Day.partOf(time: Instant): Float =
    (Duration.between(start, time).toMillis().toFloat() / Duration.between(start, end).toMillis()).coerceIn(0f, 1f)

private fun Recordings.Day.timeAt(part: Float): Instant =
    start.plusMillis((Duration.between(start, end).toMillis() * part.coerceIn(0f, 1f).toDouble()).toLong())
