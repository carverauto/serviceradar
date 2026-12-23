package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.DayLanes
import com.serviceradar.mobile.ui.drawing.TimeWindow
import java.time.Instant
import java.time.ZoneId

/** The outages of the last 24 hours. It takes the whole width of the page. */
@Composable
fun DayLanesDrawing(
    lanes: DayLanes,
    time: (Instant) -> String,
    modifier: Modifier = Modifier,
    zone: ZoneId = ZoneId.systemDefault(),
) {
    val tone = LocalTone.current
    val side = LocalPageSide.current
    val step = 31 * LocalDensity.current.fontScale
    val lines = lanes.rows.size + if (lanes.otherSites > 0) 1 else 0
    Column(modifier, Arrangement.spacedBy(Spacing.xsmall)) {
        Drawing(lanes.sentence, (step * lines + 26).dp) {
            val left = lanes(lanes, tone, side.value, step)
            times(lanes.window, lanes.window.ticks(5, zone), tone, side.value, left, step * lines) {
                label(time(it), tone.muted)
            }
        }
        if (!isLargeText()) {
            Text(
                "Outages in 24 hours. Deeper means more devices.",
                // The sentence of the drawing says it.
                Modifier.padding(horizontal = side).clearAndSetSemantics {},
                color = tone.muted,
                style = TypeScale.caption,
            )
        }
    }
}

/** Returns where the lines begin. */
private fun Pen.lanes(lanes: DayLanes, tone: Tone, side: Float, step: Float): Float {
    val names = lanes.rows.map { fitted(it.name, width * 0.36f, tone.ink, TypeScale.detail, FontWeight.Medium) }
    val widest = names.maxOfOrNull { it.width } ?: 0f
    val left = if (widest > 0) side + widest + 16 else side
    val x = { place: Float -> left + place * (width - left) }
    lanes.rows.forEachIndexed { index, row ->
        val y = step * (index + 0.35f)
        text(names[index], side, y + 1)
        bar(left, y, width - left + 8, 2f, tone.outline)
        for (block in row.blocks) {
            bar(x(block.start), y, maxOf(4f, x(block.end) - x(block.start)), block.depth, tone.critical, 1.5f)
        }
        row.named?.let { named ->
            val label = label(row.label, tone.muted)
            val end = maxOf(x(named.end), x(named.start) + 4) + 7
            val isRight = end + label.width < width - side
            text(label, if (isRight) end else x(named.start) - 7, y + 4, if (isRight) 0f else 1f, 0f)
        }
    }
    if (lanes.otherSites > 0) {
        val y = step * (lanes.rows.size + 0.35f)
        val label = label(lanes.otherSitesText, tone.muted, TypeScale.detail)
        text(label, side, y + 1)
        val start = maxOf(left, side + label.width + 10)
        bar(start, y, width - start + 8, 2f, tone.outline)
    }
    return left
}

private fun Pen.times(
    window: TimeWindow,
    ticks: List<Instant>,
    tone: Tone,
    side: Float,
    left: Float,
    y: Float,
    label: (Instant) -> Label,
) {
    val now = label("now", tone.ink, weight = FontWeight.Bold)
    text(now, width - side, y + 17, alignX = 1f)
    val end = width - side - now.width - 10
    var free = side
    for (tick in ticks) {
        val place = left + window.place(tick) * (width - left)
        val words = label(tick)
        val half = words.width / 2
        if (place - half < free || place + half > end) continue
        line(place, y + 2, place, y + 8, tone.outline)
        text(words, place, y + 17, alignX = 0.5f)
        free = place + half + 8
    }
}
