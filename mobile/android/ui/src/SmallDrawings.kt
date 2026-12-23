package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.ui.drawing.Limit
import com.serviceradar.mobile.ui.drawing.MeasuredLine
import com.serviceradar.mobile.ui.drawing.Place
import com.serviceradar.mobile.ui.drawing.Sample
import com.serviceradar.mobile.ui.drawing.TimeWindow
import java.time.Instant

/** The newest values of one measure beside its name in a row. It has no axis, so the row says the value in words. */
@Composable
fun SmallLine(samples: List<Sample>, modifier: Modifier = Modifier, limit: Limit? = null) {
    val tone = LocalTone.current
    Sketch(modifier.size(84.dp, 26.dp)) {
        val line = MeasuredLine.small(samples, limit)
        val point = { place: Place -> Offset(place.x * (width - 4), 3 + place.y * (height - 6)) }
        limit?.let {
            val y = 3 + MeasuredLine.smallLimitPlace(samples, it) * (height - 6)
            line(0f, y, width, y, tone.muted, 1f, listOf(2f, 3f))
        }
        for (run in line.runs) {
            curve(run.places.map(point), if (run.isBeyond) tone.warning else tone.muted, if (run.isBeyond) 3f else 1.6f)
        }
        line.last?.let { dot(point(it), 2.6f, tone.ink) }
    }
}

/** A time without an answer. [to] is null while it lasts, and [isUnknown] when nobody knows whether there was one. */
data class AnswerGap(val from: Instant, val to: Instant?, val isUnknown: Boolean = false)

/** Whether something answered: a thin line while it did, a block while it did not, hatched when nobody knows. */
@Composable
fun AnswerStrip(gaps: List<AnswerGap>, window: TimeWindow, modifier: Modifier = Modifier) {
    val tone = LocalTone.current
    Sketch(modifier.height(16.dp)) {
        var end = 0f
        for (gap in gaps.sortedBy { it.from }) {
            val start = maxOf(end, minOf(width - 3, window.place(gap.from) * width))
            val stop = maxOf(start + 3, window.place(gap.to ?: window.now) * width)
            bar(end, 3f, start - end - 1, 2f, tone.outline)
            if (gap.isUnknown) {
                hatch(start, 3f, stop - start, height - 3, tone.outline)
            } else {
                bar(start, 3f, stop - start, height - 3, tone.critical, 1.5f)
            }
            end = stop + 1
        }
        bar(end, 3f, width - end, 2f, tone.outline)
    }
}
