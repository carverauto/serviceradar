package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.device.DeviceState
import com.serviceradar.mobile.explore.device.Uptime
import com.serviceradar.mobile.panels.status
import com.serviceradar.mobile.state.PageLink
import com.serviceradar.mobile.state.PageText
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.R as UiR
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.UptimeLine
import com.serviceradar.mobile.ui.UptimePart
import com.serviceradar.mobile.ui.drawing.durationText
import com.serviceradar.mobile.ui.drawing.withWholeUnits
import com.serviceradar.mobile.ui.isLargeText
import java.time.Duration
import java.time.Instant

/** How much of the last 7 days a device was online, with its last outages and a way to all times. */
@Composable
internal fun Availability(uptime: Uptime, formats: Formats, now: Instant) = Column {
    val start = uptime.parts.first().from
    val whole = Duration.between(start, now).toMillis().toFloat()
    val place = { at: Instant -> Duration.between(start, at).toMillis() / whole }
    val parts = uptime.parts.map { part ->
        when (part.state) {
            DeviceState.ONLINE -> UptimePart(UptimePart.Kind.ONLINE, place(part.from), place(part.to))

            DeviceState.UNKNOWN -> UptimePart(UptimePart.Kind.UNKNOWN, place(part.from), place(part.to))

            DeviceState.OFFLINE ->
                UptimePart(UptimePart.Kind.OFFLINE, place(part.from), place(part.to), durationText(part.length))
        }
    }
    SectionHeader(uptime.title.withWholeUnits)
    uptime.detail?.let { PageText(it.withWholeUnits, Modifier.padding(bottom = 12.dp)) }
    if (!isLargeText()) {
        val sentence = listOfNotNull(uptime.title, uptime.detail).joinToString(". ", postfix = ".")
        UptimeLine(parts, formats.point(start, now), stringResource(R.string.now), sentence)
    }
    // The one that goes on stands at the top of the page.
    val outages = uptime.parts.filter { it.state == DeviceState.OFFLINE && it.to < now }.takeLast(MOST_OUTAGES)
    for (outage in outages.reversed()) {
        val length = stringResource(R.string.offline_for, durationText(outage.length))
        Outage(formats.moment(outage.from, now), length)
    }
    if (parts.size > 1) {
        var isOpen by rememberSaveable { mutableStateOf(false) }
        PageLink(stringResource(R.string.all_times), { isOpen = true })
        if (isOpen) AllTimes(uptime, formats, now, onClose = { isOpen = false })
    }
}

private const val MOST_OUTAGES = 3

@Composable
private fun Outage(time: String, length: String) = FlowRow(
    Modifier.semantics(mergeDescendants = true) {}
        .padding(horizontal = LocalPageSide.current).padding(top = Spacing.small),
    Arrangement.spacedBy(Spacing.small),
) {
    val palette = LocalPalette.current
    Text(time, color = palette.muted, style = TypeScale.detail)
    Text(length, color = palette.ink, style = TypeScale.detail)
}

/** Each time of the last 7 days with its state, the newest first. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun AllTimes(uptime: Uptime, formats: Formats, now: Instant, onClose: () -> Unit) {
    val palette = LocalPalette.current
    ModalBottomSheet(
        onClose,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = isLargeText()),
        containerColor = palette.canvas,
        contentColor = palette.ink,
    ) {
        LazyColumn(contentPadding = PaddingValues(bottom = Spacing.large)) {
            item { SectionHeader(stringResource(R.string.last_7_days), Modifier.offset(y = (-12).dp)) }
            items(uptime.lines(formats, now)) { line ->
                Row(
                    Modifier.semantics(mergeDescendants = true) {}.fillMaxWidth()
                        .padding(horizontal = LocalPageSide.current, vertical = 10.dp),
                    Arrangement.spacedBy(14.dp),
                    Alignment.CenterVertically,
                ) {
                    DeviceSign(line.state)
                    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(line.title.withWholeUnits, color = palette.ink, style = TypeScale.heading)
                        Text(line.detail.withWholeUnits, color = palette.muted, style = TypeScale.detail)
                    }
                }
            }
        }
    }
}

/** The sign of a [state]. The words beside it say the same. */
@Composable
internal fun DeviceSign(state: DeviceState, size: Dp = 22.dp) {
    val palette = LocalPalette.current
    val (icon, color) = when (state) {
        DeviceState.OFFLINE -> UiR.drawable.ic_offline to palette.status(Status.CRITICAL).foreground
        DeviceState.ONLINE -> UiR.drawable.ic_sign_resolved to palette.muted
        DeviceState.UNKNOWN -> Status.UNKNOWN.icon to palette.muted
    }
    Icon(painterResource(icon), contentDescription = null, Modifier.size(size), color)
}
