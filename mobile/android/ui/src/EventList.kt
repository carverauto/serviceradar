package com.serviceradar.mobile.ui

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.AlertSign
import com.serviceradar.mobile.ui.drawing.EventLanes
import com.serviceradar.mobile.ui.drawing.EventMark
import com.serviceradar.mobile.ui.drawing.Trouble

/** One entry of the event list. */
data class EventItem(
    val id: String,
    val time: String,
    val title: String,
    val detail: String,
    val mark: EventMark,
    val sign: AlertSign? = null,
)

/**
 * What happened, with the newest entry on top. A coloured bar runs from what is still open up to now. Without [onOpen]
 * the entries cannot be pressed.
 */
@Composable
fun EventList(items: List<EventItem>, modifier: Modifier = Modifier, onOpen: ((String) -> Unit)? = null) {
    val lanes = remember(items) { EventLanes(items.map { it.mark }) }
    val timeWidth = timeWidth(items)
    Column(modifier.fillMaxWidth()) {
        items.forEachIndexed { index, item ->
            val press = onOpen?.let { Modifier.clickable { it(item.id) } } ?: Modifier
            val row = Modifier.fillMaxWidth().then(press).semantics(mergeDescendants = true) {}
            if (isLargeText()) LargeEntry(item, row) else Entry(items, index, lanes, timeWidth, row)
        }
    }
}

private val TIME_STYLE = TypeScale.detail.copy(fontWeight = FontWeight.SemiBold)

/** Of the longest time, because a clock with AM and PM and a day of the month need more room. */
@Composable
private fun timeWidth(items: List<EventItem>): Dp {
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current
    val widest = remember(items, density, measurer) {
        items.map { it.time }.distinct().maxOfOrNull { measurer.measure(it, TIME_STYLE).size.width } ?: 0
    }
    return with(density) { maxOf(54.dp * fontScale, widest.toDp() + Spacing.small) }
}

@Composable
private fun LargeEntry(item: EventItem, modifier: Modifier) {
    Column(
        modifier.padding(horizontal = LocalPageSide.current, vertical = 10.dp),
        Arrangement.spacedBy(Spacing.xsmall),
    ) {
        Row(horizontalArrangement = Arrangement.spacedBy(Spacing.small)) {
            Text(item.time, style = TypeScale.label)
            item.sign?.let { SignMark(it) }
        }
        Words(item)
    }
}

@Composable
private fun Entry(items: List<EventItem>, index: Int, lanes: EventLanes, timeWidth: Dp, modifier: Modifier) {
    val item = items[index]
    val tone = LocalTone.current
    val side = LocalPageSide.current
    Row(modifier.laneBars(items, index, lanes, (side + timeWidth).value)) {
        Text(
            item.time,
            Modifier.padding(start = side, top = 10.dp).width(timeWidth),
            maxLines = 1,
            softWrap = false,
            style = TIME_STYLE,
        )
        Row(
            Modifier.padding(start = (22 + lanes.count * 9).dp).weight(1f)
                .drawBehind {
                    if (index < items.lastIndex) {
                        drawRect(tone.line, Offset(0f, size.height - 1), size.copy(height = 1f))
                    }
                }
                .padding(top = 10.dp, bottom = 11.dp, end = side),
            Arrangement.spacedBy(10.dp),
            Alignment.Top,
        ) {
            Words(item, Modifier.weight(1f))
            item.sign?.let { SignMark(it, size = 20.dp) }
        }
    }
}

@Composable
private fun Words(item: EventItem, modifier: Modifier = Modifier) {
    val tone = LocalTone.current
    Column(modifier, Arrangement.spacedBy(2.dp)) {
        // What is over is quieter than what is open.
        val ink = if (item.mark is EventMark.Over) tone.muted else tone.ink
        NameText(item.title, style = TypeScale.heading, color = ink)
        if (item.detail.isNotEmpty()) NameText(item.detail, style = TypeScale.detail, color = tone.muted)
    }
}

/** Each row draws its part of the bars, so that a long entry makes them longer. */
@Composable
private fun Modifier.laneBars(items: List<EventItem>, index: Int, lanes: EventLanes, left: Float): Modifier {
    val tone = LocalTone.current
    val canvas = LocalPalette.current.canvas
    val measurer = rememberTextMeasurer(cacheSize = 0)
    val middle = 20 * LocalDensity.current.fontScale
    val laneX = { lane: Int -> left + 12 + lane * 9 }
    val color = { trouble: Trouble -> if (trouble == Trouble.CRITICAL) tone.critical else tone.warning }
    val laneColor = { lane: Int ->
        (items[lanes.lanes.indexOf(lane)].mark as? EventMark.Open)?.let { color(it.trouble) } ?: Color.Unspecified
    }
    return drawBehind {
        scale(if (layoutDirection == LayoutDirection.Rtl) -1f else 1f, 1f) {
            Pen(this, measurer).run {
                bar(left + 4, 0f, 1.5f, if (index == items.lastIndex) middle else height, tone.outline)
                for (lane in lanes.passing(index)) bar(laneX(lane), 0f, 5.5f, height, laneColor(lane))
                when (val mark = items[index].mark) {
                    is EventMark.Open -> {
                        val lane = lanes.lanes[index]
                        if (lane == null) {
                            bar(left + 2, middle - 5, 5.5f, 10f, color(mark.trouble), 2.75f)
                        } else {
                            // Only the lower end is round.
                            bar(laneX(lane), 0f, 5.5f, middle, laneColor(lane))
                            bar(laneX(lane), middle - 5.5f, 5.5f, 11f, laneColor(lane), 2.75f)
                        }
                    }

                    is EventMark.Over -> {
                        val length = EventLanes.length(mark.length)
                        bar(left - 0.5f, middle - length / 2 - 2.5f, 10.5f, length + 5, canvas, 5f)
                        bar(left + 2, middle - length / 2, 5.5f, length, tone.muted, 2.75f)
                    }

                    EventMark.Action -> {
                        dot(Offset(left + 4.75f, middle), 7f, canvas)
                        dot(Offset(left + 4.75f, middle), 5f, tone.ink)
                    }
                }
            }
        }
    }
}
