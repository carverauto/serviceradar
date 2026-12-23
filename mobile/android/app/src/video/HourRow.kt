package com.serviceradar.mobile.video

import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectDragGesturesAfterLongPress
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.cameras.DayAxis
import com.serviceradar.mobile.cameras.RecordedPart
import com.serviceradar.mobile.cameras.Thumbnail
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.LineText
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.hatch
import com.serviceradar.mobile.ui.rememberFormats
import java.time.Instant

/** The height of an hour. Its times and words grow a little with the text, as far as there is room. */
private val HOUR = 112.dp
private val BAR = 16.dp
private val PICTURE = DpSize(124.dp, 70.dp)
private const val MOST_TEXT = 1.15f

/** The times of a day with 12-hour clocks have more letters. */
private const val SHORT_TIME = 5
private const val HALF_HOUR = 1_800L
private const val HALF_HAS_ROOM = 0.62

/** Text that stands in a drawing of a fixed size. */
@Composable
internal fun SmallerText(content: @Composable () -> Unit) {
    val density = LocalDensity.current
    val smaller = Density(density.density, minOf(density.fontScale, MOST_TEXT))
    CompositionLocalProvider(LocalDensity provides smaller, content = content)
}

/**
 * One hour of the day, or its part until now. What was not recorded is hatched and says how long. A tap goes to a time. A
 * finger that stays moves along the day.
 */
@Composable
internal fun HourRow(
    timeline: DayTimeline,
    index: Int,
    row: DayAxis.Row,
    pictures: Map<String, Thumbnail.Picture>,
    onJump: (Instant) -> Unit,
) = SmallerText {
    val palette = LocalPalette.current
    val formats = rememberFormats()
    val side = LocalPageSide.current
    val times = if (formats.time(timeline.axis.start).length > SHORT_TIME) 78.dp else 58.dp
    val bar = side + times * LocalDensity.current.fontScale.coerceAtLeast(1f)
    val words = bar + 34.dp
    Box(
        Modifier.fillMaxWidth().height(HOUR * row.length.toFloat())
            .dayTouch(timeline, row, onJump)
            .drawWithContent {
                drawHour(row, bar.toPx(), palette.chart.first(), palette.outline)
                drawContent()
                val time = timeline.time
                if (time == null && index == 0) drawMark(0f, bar.toPx(), size.width, palette.brand)
                if (time != null && index == timeline.axis.indexOf(time)) {
                    val y = row.placeOf(time).toFloat().coerceAtLeast(0f) * HOUR.toPx()
                    // A recorded time leaves the words beside the day alone.
                    drawMark(y, bar.toPx(), (bar + BAR + 14.dp).toPx(), palette.brand)
                }
            },
    ) {
        // An hour stands on its line, between this row and the next.
        val label = @Composable { time: Instant, up: Dp, isFull: Boolean ->
            Text(
                formats.time(time),
                Modifier.align(Alignment.BottomStart).padding(start = side).offset(y = 10.dp - up)
                    .clearAndSetSemantics {},
                color = if (isFull) palette.ink else palette.muted,
                maxLines = 1,
                style = if (isFull) TypeScale.label else TypeScale.detail,
            )
        }
        label(row.from, 0.dp, true)
        if (row.length > HALF_HAS_ROOM) label(row.from.plusSeconds(HALF_HOUR), HOUR / 2, false)
        for (note in row.notes) {
            Column(
                Modifier.offset(y = HOUR * note.place.toFloat()).height(HOUR * DayAxis.NOTE.toFloat())
                    .padding(start = words, end = side).semantics(mergeDescendants = true) {},
                Arrangement.Center,
            ) {
                LineText(stringResource(R.string.not_recorded_for, note.gap.length), TypeScale.label, palette.ink)
                note.gap.reason?.let { LineText(it, TypeScale.detail, palette.muted) }
            }
        }
        row.picture?.let { picture ->
            Row(
                Modifier.offset(words, HOUR * picture.place.toFloat()).clearAndSetSemantics {},
                Arrangement.spacedBy(10.dp),
                Alignment.CenterVertically,
            ) {
                Box(Modifier.size(PICTURE).clip(RoundedCornerShape(Radius.small)).background(palette.subtle)) {
                    pictures[picture.block]?.let { Jpeg(it.jpeg, description = null, ContentScale.Crop) }
                }
                Text(formats.time(picture.time), color = palette.ink, style = TypeScale.label)
            }
        }
    }
}

@Composable
private fun Modifier.dayTouch(timeline: DayTimeline, row: DayAxis.Row, onJump: (Instant) -> Unit): Modifier {
    val jump by rememberUpdatedState(onJump)
    val scrub by rememberUpdatedState(timeline.onScrub)
    val axis by rememberUpdatedState(timeline.axis)
    // A finger that stays goes on beyond the hour that it began in.
    return pointerInput(row.to) {
        val at = { y: Float -> axis.timeAt(axis.hoursTo(row.to) + y / HOUR.toPx()) }
        detectTapGestures { jump(at(it.y)) }
    }.pointerInput(row.to) {
        val at = { y: Float -> axis.timeAt(axis.hoursTo(row.to) + y / HOUR.toPx()) }
        var time = row.to
        detectDragGesturesAfterLongPress(
            onDragStart = {
                time = at(it.y)
                scrub(time)
            },
            onDragEnd = {
                scrub(null)
                jump(time)
            },
            onDragCancel = { scrub(null) },
        ) { change, _ ->
            time = at(change.position.y)
            scrub(time)
        }
    }
}

private fun DrawScope.drawHour(row: DayAxis.Row, left: Float, recorded: Color, missing: Color) {
    fun column(part: RecordedPart): Pair<Offset, Size> {
        val top = row.placeOf(part.to).toFloat() * HOUR.toPx()
        // A short one can still be seen.
        val height = maxOf(row.placeOf(part.from).toFloat() * HOUR.toPx() - top, 1.dp.toPx())
        return Offset(left, top) to Size(BAR.toPx(), height)
    }
    for (gap in row.gaps) column(gap).let { (place, size) -> hatch(place, size, missing) }
    for (part in row.recorded) column(part).let { (place, size) -> drawRect(recorded, place, size) }
}

/** Where the picture above is from. */
private fun DrawScope.drawMark(y: Float, bar: Float, right: Float, color: Color) = drawLine(
    color,
    Offset(bar - 10.dp.toPx(), y),
    Offset(right, y),
    3.dp.toPx(),
    StrokeCap.Round,
)
