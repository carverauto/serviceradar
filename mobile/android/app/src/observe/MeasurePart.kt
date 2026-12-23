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
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.MeasureLine
import com.serviceradar.mobile.explore.device.title
import com.serviceradar.mobile.panels.Choice
import com.serviceradar.mobile.state.PageText
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.MeasureChart
import com.serviceradar.mobile.ui.RetryButton
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.SegmentRow
import com.serviceradar.mobile.ui.drawing.LimitDrawing
import java.time.Instant

/** One measure of a device over time, with its value at the moment that a finger chooses. */
@Composable
internal fun MeasurePart(screen: DeviceScreen, page: DevicePage, formats: Formats, now: Instant) {
    val measures = page.measures()
    val measure = page.measure() ?: return
    if (measures.size == 1) {
        SectionHeader(measure.title)
    } else {
        SectionHeader(DeviceSection.MEASURES.title)
        val inner = Modifier.padding(horizontal = LocalPageSide.current)
        SegmentRow(measures.map { it.title }, measures.indexOf(measure), inner) { screen.choose(measures[it]) }
    }
    val line = remember(page, now) { page.measureLine(now) }
    val (_, range, at) = page.choice
    val retry = { screen.retry(DeviceSection.MEASURES) }.takeIf { page.measured is PartState.Failed }
    OverTime(measure.title, measure::text, line, at, range, screen::choose, screen::choose, retry, formats, now)
}

/**
 * Something measured over a [range], with its value at the moment [at], which a finger chooses. Null is the last one.
 * [line] is null while it loads, and [onRetry] when nothing failed.
 */
@Composable
internal fun OverTime(
    title: String,
    text: (Double) -> String,
    line: MeasureLine?,
    at: Instant?,
    range: TimeRange,
    onRange: (TimeRange) -> Unit,
    onChoose: (Instant) -> Unit,
    onRetry: (() -> Unit)?,
    formats: Formats,
    now: Instant,
) {
    val sample = line?.at(at)
    val value = sample?.value?.let(text)
    val shown = at ?: sample?.at
    val moment = shown?.let { formats.moment(it, now) }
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
            if (value != null) Text(value, color = palette.ink, style = TypeScale.metric)
            val words = when {
                line == null || moment == null -> null
                value == null -> stringResource(R.string.not_measured_at, moment)
                else -> stringResource(R.string.at_time, moment)
            }
            words?.let { Text(it, Modifier.padding(bottom = 6.dp), color = palette.muted, style = TypeScale.detail) }
        }
        Choice(stringResource(R.string.time_range), range, TimeRange.entries, { it.title }, range.title, onRange)
    }
    if (onRetry != null) return RetryButton(onRetry)
    if (line == null) return CenteredProgress()
    val drawing = remember(line) {
        LimitDrawing.of(line.samples, limit = null, line.end, line.start, hasZero = true)
    } ?: return PageText(stringResource(R.string.not_measured), Modifier.padding(vertical = Spacing.medium))
    MeasureChart(
        drawing,
        shown,
        listOfNotNull(title, value, moment).joinToString(", "),
        text,
        { formats.moment(it, now) },
        stringResource(R.string.now),
        onChoose,
        Modifier.padding(top = Spacing.small),
    )
}
