package com.serviceradar.mobile.video

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.cameras.DayAxis
import com.serviceradar.mobile.cameras.RecordingText
import com.serviceradar.mobile.cameras.Recordings
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.state.PageText
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.hatch
import com.serviceradar.mobile.ui.isLargeText
import java.time.Duration
import java.time.Instant

/** What the day needs to draw itself, and what a finger on it does. */
internal class DayTimeline(
    val axis: DayAxis,
    /** It is marked. Null for the end of the day, where the live picture is. */
    val time: Instant?,
    val hasGaps: Boolean,
    /** Gets null when the finger is gone. */
    val onScrub: (Instant?) -> Unit,
)

/** Null while the day is not here, and when nothing was recorded on it. */
@Composable
internal fun rememberTimeline(
    recordings: Recordings,
    isShown: Boolean,
    finger: MutableState<Instant?>,
    now: Instant,
): DayTimeline? {
    val day by recordings.day.collectAsState()
    val state by recordings.recorded.state.collectAsState()
    val playback by recordings.playback.collectAsState()
    val recorded = (state as? PartState.Shown)?.value ?: return null
    val axis = remember(day, recorded, now) { DayAxis(day, recorded, now) }
    val time = finger.value ?: playback?.at?.takeIf { isShown }
    return DayTimeline(axis, time, axis.rows.any { it.gaps.isNotEmpty() }) {
        finger.value = it
        recordings.scrub(it)
    }
}

/** The recordings of one day from the newest down to midnight, with the ways to another day and to a time. */
internal fun LazyListScope.recordingsDay(
    recordings: Recordings,
    timeline: DayTimeline?,
    place: Place,
    screen: CameraScreen,
) {
    item(key = "recordings") {
        val day by recordings.day.collectAsState()
        val open = { chosen: Recordings.Day ->
            screen.show(CameraScreen.Part.RECORDINGS)
            recordings.open(chosen)
        }
        if (isLargeText()) {
            SectionHeader(stringResource(R.string.recordings))
            DayChoice(day, open, Modifier.padding(horizontal = LocalPageSide.current - 12.dp))
        } else {
            SectionHeader(stringResource(R.string.recordings)) { DayChoice(day, open, Modifier.offset(x = 12.dp)) }
        }
    }
    if (timeline == null) {
        item(key = "recorded") {
            when (val state = recordings.recorded.state.collectAsState().value) {
                PartState.Loading, is PartState.Shown -> CenteredProgress()
                PartState.Empty -> PageText(RecordingText.NOTHING_RECORDED)
                is PartState.Failed -> Notice(place.describe(state.error), recordings.recorded::refresh)
            }
        }
        return
    }
    item(key = "legend") {
        val failure = (recordings.recorded.state.collectAsState().value as? PartState.Shown)?.failure
        Column {
            failure?.let { Notice(place.describe(it), recordings.recorded::refresh) }
            Legend(recordings, timeline, screen::jumpTo)
        }
    }
    itemsIndexed(timeline.axis.rows, key = { _, row -> row.from.toEpochMilli() }) { index, row ->
        val pictures by recordings.pictures.collectAsState()
        HourRow(timeline, index, row, pictures, screen::jumpTo)
    }
}

/** What the timeline has, and the way to a time to the minute. */
@Composable
private fun Legend(recordings: Recordings, timeline: DayTimeline, onJump: (Instant) -> Unit) {
    val day by recordings.day.collectAsState()
    val axis = timeline.axis
    val label = stringResource(R.string.timeline)
    val time = timeline.time?.let { rememberTimes(day.zone).second(it) }
    val whole = Duration.between(axis.start, axis.end).toMillis()
    // A screen reader moves along the day here, in steps of ten minutes.
    val slider = Modifier.clearAndSetSemantics {
        contentDescription = label
        time?.let { stateDescription = it }
        val part = Duration.between(axis.start, timeline.time ?: axis.end).toMillis().toFloat() / whole
        progressBarRangeInfo = ProgressBarRangeInfo(part, 0f..1f, steps = (whole / STEP.toMillis()).toInt())
        setProgress {
            onJump(axis.start.plusMillis((whole * it.coerceIn(0f, 1f).toDouble()).toLong()))
            true
        }
    }
    FlowRow(
        Modifier.fillMaxWidth().padding(horizontal = LocalPageSide.current).padding(bottom = 10.dp),
        Arrangement.SpaceBetween,
        itemVerticalAlignment = Alignment.CenterVertically,
    ) {
        FlowRow(slider, Arrangement.spacedBy(Spacing.medium)) {
            val palette = LocalPalette.current
            val sign = Modifier.size(12.dp)
            Entry(R.string.recorded, sign.background(palette.chart.first(), RoundedCornerShape(3.dp)))
            if (timeline.hasGaps) {
                Entry(R.string.not_recorded, sign.drawBehind { hatch(Offset.Zero, size, palette.outline) })
            }
        }
        TimeChoice(day, timeline.time ?: axis.end, onJump)
    }
}

@Composable
private fun Entry(text: Int, sign: Modifier) =
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(sign)
        Text(stringResource(text), color = LocalPalette.current.muted, style = TypeScale.caption)
    }

/** Shows the hour of the [timeline] that the user went to, and tells the [recordings] which pictures are in sight. */
@Composable
internal fun FollowDay(timeline: DayTimeline, list: LazyListState, recordings: Recordings, isStill: Boolean) {
    val axis = timeline.axis
    val hour = timeline.time?.let { axis.rows[axis.indexOf(it)].from.toEpochMilli() }
    LaunchedEffect(hour) {
        if (hour == null || isStill) return@LaunchedEffect
        val seen = list.layoutInfo.visibleItemsInfo
        val end = list.layoutInfo.viewportEndOffset
        val isSeen = seen.any { it.key == hour && it.offset + it.size / 2 in 0..end }
        // The header and the legend stand before the hours.
        val index = axis.rows.indexOfFirst { it.from.toEpochMilli() == hour } + 2
        if (!isSeen) list.animateScrollToItem(maxOf(0, index - 1))
    }
    val rows by rememberUpdatedState(axis.rows)
    LaunchedEffect(list, recordings) {
        snapshotFlow {
            val seen = list.layoutInfo.visibleItemsInfo.mapTo(mutableSetOf<Any?>()) { it.key }
            rows.filter { it.from.toEpochMilli() in seen }.mapNotNull { it.picture?.block }
        }.collect { recordings.seeBlocks(it) }
    }
    DisposableEffect(recordings) { onDispose { recordings.seeBlocks(emptyList()) } }
}

private val STEP: Duration = Duration.ofMinutes(10)
