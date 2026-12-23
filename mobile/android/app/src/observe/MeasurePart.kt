package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.MeasureView
import com.serviceradar.mobile.explore.device.title
import com.serviceradar.mobile.panels.Choice
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.MeasureChart
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.SegmentRow
import com.serviceradar.mobile.ui.drawing.LimitDrawing
import java.time.Instant

/** One measure of a device over time, with its value at the moment that a finger chooses. */
@Composable
internal fun MeasurePart(screen: DeviceScreen, page: DevicePage, place: Place, formats: Formats, now: Instant) {
    val measures = page.measures()
    val measure = page.measure() ?: return
    if (measures.size == 1) {
        SectionHeader(measure.title)
    } else {
        SectionHeader(DeviceSection.MEASURES.title)
        val inner = Modifier.padding(horizontal = LocalPageSide.current)
        SegmentRow(measures.map { it.title }, measures.indexOf(measure), inner) { screen.choose(measures[it]) }
    }
    val view = remember(page, formats, now) { page.measureView(formats, now) } ?: return
    val retry = { screen.retry(DeviceSection.MEASURES) }
    OverTime(view, screen::choose, screen::choose, retry, place, formats, now)
}

/** Something measured over a range, with its value at the moment that a finger chooses. */
@Composable
internal fun OverTime(
    view: MeasureView,
    onRange: (TimeRange) -> Unit,
    onChoose: (Instant) -> Unit,
    onRetry: () -> Unit,
    place: Place,
    formats: Formats,
    now: Instant,
) {
    Row(
        Modifier.padding(horizontal = LocalPageSide.current).padding(top = 12.dp),
        Arrangement.spacedBy(Spacing.small),
        Alignment.CenterVertically,
    ) {
        FlowRow(
            Modifier.weight(1f).semantics(mergeDescendants = true) {},
            Arrangement.spacedBy(Spacing.small),
            itemVerticalAlignment = Alignment.Bottom,
        ) {
            val palette = LocalPalette.current
            (view.value ?: view.message)?.let { Text(it, color = palette.ink, style = TypeScale.metric) }
            view.moment?.let {
                val words = stringResource(R.string.at_time, it)
                Text(words, Modifier.padding(bottom = 6.dp), color = palette.muted, style = TypeScale.detail)
            }
        }
        val range = view.range
        Choice(stringResource(R.string.time_range), range, TimeRange.entries, { it.title }, range.title, onRange)
    }
    view.failure?.let { Notice(place.describe(it), onRetry, Modifier.padding(top = Spacing.small)) }
    if (view.isLoading) return CenteredProgress()
    val line = view.line ?: return
    val drawing = remember(line) {
        LimitDrawing.of(line.samples, limit = null, line.end, line.start, hasZero = true)
    } ?: return
    MeasureChart(
        drawing,
        view.at,
        listOfNotNull(view.title, view.value ?: view.message, view.moment).joinToString(", "),
        view.text,
        { formats.moment(it, now) },
        stringResource(R.string.now),
        onChoose,
        Modifier.padding(top = Spacing.small),
    )
}
