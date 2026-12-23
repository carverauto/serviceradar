package com.serviceradar.mobile.ui

import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.FailedSite
import com.serviceradar.mobile.ui.drawing.FailureOrder
import com.serviceradar.mobile.ui.drawing.SiteOrder
import java.time.Instant

/**
 * Who stopped answering first. The page gives it its whole width: what is still open runs off the edge. [end] is the
 * time there, for a state that is not the one of now.
 */
@Composable
fun FailureOrderDrawing(
    order: FailureOrder,
    time: (Instant) -> String,
    modifier: Modifier = Modifier,
    end: String = "now",
) {
    val tone = LocalTone.current
    val side = LocalPageSide.current.value
    val top = 26 * LocalDensity.current.fontScale
    Drawing(order.sentence(time), (top + order.height + 4).dp, modifier) {
        val counts = order.rows.map { row ->
            row.count?.let { label("$it", tone.ink, TypeScale.detail, FontWeight.Bold) }
        }
        val countWidth = counts.filterNotNull().maxOfOrNull { it.width + 10 } ?: 0f
        val names = order.rows.map { row ->
            val weight = if (row.isFirst) FontWeight.Bold else FontWeight.Medium
            fitted(row.name, width * 0.45f - countWidth, tone.ink, TypeScale.detail, weight)
        }
        val left = side + names.maxOf { it.width } + countWidth + 12
        val x = { place: Float -> left + place * (width - left) }
        val first = x(order.firstPlace)

        line(first, top - 7, first, top + order.height + 4, tone.ink)
        val title = label(time(order.first), tone.ink, TypeScale.detail, FontWeight.Bold)
        val now = label(end, tone.muted)
        val free = width - side - now.width - 8
        val half = title.width / 2
        text(title, minOf(maxOf(first, side + half), free - half), (top - 7) / 2, alignX = 0.5f)
        text(now, width - side, (top - 7) / 2, alignX = 1f)

        order.rows.forEachIndexed { index, row ->
            val middle = top + row.top + row.height / 2
            text(names[index], side, middle)
            counts[index]?.let { text(it, left - 12, middle, alignX = 1f) }
            // A band has one line for all of it, at the first of its steps.
            for (bar in if (order.isBands) row.bars.take(1) else row.bars) {
                val y = top + bar.top + bar.height / 2
                line(left, y, x(bar.start) - 2, y, tone.outline)
            }
            for (bar in row.bars) {
                val start = x(bar.start)
                bar(start, top + bar.top, width - start + 8, bar.height, tone.critical, Radius.bar.value)
            }
        }
    }
}

/** The same for several sites. The pale part of a block is what still answers there. */
@Composable
fun SiteOrderDrawing(
    sites: List<FailedSite>,
    now: Instant,
    time: (Instant) -> String,
    modifier: Modifier = Modifier,
    end: String = "now",
) {
    val tone = LocalTone.current
    val side = LocalPageSide.current.value
    val scale = LocalDensity.current.fontScale
    val top = 26 * scale
    val order = SiteOrder.of(sites, now, 40 * scale) ?: return
    Drawing(order.sentence(time), (top + order.height).dp, modifier) {
        val names = order.rows.map {
            fitted(it.site.name, width * 0.36f, tone.ink, TypeScale.detail, FontWeight.Bold)
        }
        val numbers = order.rows.map { label("${it.site.offline} of ${it.site.devices}", tone.ink, TypeScale.detail) }
        val left = side + (names + numbers).maxOf { it.width } + 20
        text(label(end, tone.muted), width - side, 10f, alignX = 1f)
        order.rows.forEachIndexed { index, row ->
            val start = left + row.start * (width - left)
            val middle = top + row.top + row.height / 2
            text(names[index], side, middle, alignY = 1f)
            text(numbers[index], side, middle, alignY = 0f)
            line(left, middle, start - 2, middle, tone.outline)
            val at = label(time(row.site.at), tone.ink, TypeScale.detail, FontWeight.Bold)
            text(at, start - 7, middle - 2, alignX = 1f, alignY = 1f)
            val blockTop = top + row.blockTop
            val length = width - start + 8
            val radius = Radius.bar.value
            bar(start, blockTop, length, row.blockHeight, tone.critical.copy(alpha = 0.22f), radius)
            val offlineTop = blockTop + row.blockHeight - row.offlineHeight
            bar(start, offlineTop, length, row.offlineHeight, tone.critical, radius)
        }
    }
}
